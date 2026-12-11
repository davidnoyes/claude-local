# claude-local

Run [Claude Code](https://code.claude.com/docs) against a local coding model on Windows: **Qwen4 35B-A3B** by default,
or another model you choose, served by [llama.cpp](https://github.com/ggml-org/llama.cpp)'s `llama-server` and started
with one command, `claude-local`.

Everything stays on your PC: no API key, no usage costs. Plain `claude` keeps using your normal Claude login.

The model can also read images: paste a screenshot into Claude Code and ask about it (see [Vision](#vision)).

The setup installs only what running the model needs: llama.cpp, the model and, if missing, Claude Code. If you want
Claude Code to run the code it writes, install that language yourself (for example Python: `winget install Python.Python.3.14`).

## Install

Open **Windows Terminal** (PowerShell, as your normal user, not as administrator) and paste:

```powershell
irm https://raw.githubusercontent.com/davidnoyes/claude-local/main/install.ps1 | iex
```

It downloads the setup files to `%USERPROFILE%\claude-local-setup` and runs them. It asks which model to use (press
Enter for the recommended one) and otherwise only asks a question if your PC is below the recommended specs. Running it
again is safe: finished steps are skipped.

When it says **Setup complete**, open a new terminal window, go to a project folder and run:

```powershell
claude-local
```

## Models

| # | Model | File | Size | Notes |
|---|-------|------|------|-------|
| 1 | Qwen4 35B-A3B | [`unsloth/Qwen4-35B-A3B-GGUF`](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF) `UD-IQ4_XS` | 32.0 GB (2 files) | Default |
| 2 | Qwen3.6 35B-A3B | [`lmstudio-community/Qwen3.6-35B-A3B-GGUF`](https://huggingface.co/lmstudio-community/Qwen3.6-35B-A3B-GGUF) `Q4_K_M` | 21.2 GB | Smallest; uses the chat template fix below |
| 3 | Qwen4 35B-A3B Uncensored | [`AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF`](https://huggingface.co/AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF) `AD-IQ4_XS` | 35.4 GB | Third-party edit with refusals removed |
| 4 | Any other GGUF model | A public Hugging Face repo you name | | You pick a file from the repo's list |

For option 4, give the repo as `owner/name`, `owner/name:QUANT` or its URL. The setup lists the repo's GGUF files with
their sizes and how they are likely to fit your GPU and RAM; files split into parts are offered as one choice.

The three listed models are pinned to a fixed commit of their Hugging Face repo and checked against their SHA-256 after
downloading. Run the setup again to switch models; downloaded models are kept, so switching back needs no new download.

The Qwen4 models have 35B parameters with 3B active per token, plus a 20B n-gram embedding table that llama.cpp reads
from disk as needed, so they run on a 16 GB GPU with 32 GB of RAM. Keep the model on an SSD.

## Requirements

|                 | Tested with                          | Should also work (untested)               |
|-----------------|--------------------------------------|-------------------------------------------|
| GPU             | AMD Radeon RX 9070 XT, 16 GB VRAM    | any GPU with Vulkan drivers, 12-16 GB VRAM |
| RAM             | 32 GB                                | 32 GB (less: use a smaller context or model) |
| Disk            | -                                    | the model's size plus ~5 GB (~37 GB for the default) |
| OS              | Windows 11                           | Windows 10 (1803 or later)                 |

Speed on the tested PC with Qwen4 35B-A3B (Uncensored, `AD-IQ4_XS`) and the tuned settings below: about 52 tokens/s
output and about 1,800-2,000 tokens/s prompt reading, with a 131K context and a ~30 s model load. With llama.cpp's
defaults the same PC managed 27 tokens/s output and 317 tokens/s prompt reading. Qwen3.6 with defaults: about 38 tokens/s.

Qwen4 thinks before it answers, and on harder requests that can take a minute or more before any output appears.
Claude Code shows this as a spinner.

## What the setup does

1. Checks GPU memory, RAM and the PowerShell script policy (sets it to `RemoteSigned` for your user if scripts are blocked), asks which model to use and checks there is room for it.
2. Installs Claude Code with its official installer, if missing. Nothing else is installed beyond what running the model needs.
3. Downloads llama.cpp build `b12977` (release v1.1.1, Vulkan, x64) and verifies its SHA-256.
4. Downloads the model and its vision projector (`mmproj`, ~0.9 GB) to `%USERPROFILE%\models\<owner>\<name>` (Qwen3.6: `%USERPROFILE%\models\Qwen3.6-35B-A3B-GGUF`) and verifies their SHA-256. An existing copy, including one downloaded by LM Studio, is reused. It uses Windows' built-in `curl`, or [aria2](https://aria2.github.io/) with 16 connections if you have it installed (`winget install aria2.aria2`), which can be much faster on some connections. An interrupted download resumes when you run the setup again.
5. Writes the server settings to `%USERPROFILE%\llama.cpp\local-qwen.json`, including the [speed settings](#speed-settings) for the chosen model.
6. Adds the commands below to your Windows PowerShell profile (between `# >>> local-qwen` / `# <<< local-qwen` markers).
7. Starts `llama-server` and tests it end to end: a reply, the token counts Claude Code relies on and, with vision on, reading a word from a test image.

## Commands

| Command          | What it does                                                                                  |
|------------------|-----------------------------------------------------------------------------------------------|
| `claude-local`   | Starts the server if it isn't running, then opens Claude Code on the local model. Takes any `claude` arguments. |
| `Start-LocalQwen`| Starts the server only (it keeps running after the window closes).                            |
| `Stop-LocalQwen` | Stops the server and frees the VRAM and RAM the model holds.                                  |

The server log is `%USERPROFILE%\llama.cpp\llama-server.log`; the previous run's is kept as `llama-server.prev.log`.
If the server stops unexpectedly, the reason is at the end of the log.

## Speed settings

The setup writes `llama-server` settings for each built-in model to `TunedArgs` in `local-qwen.json`. They were
benchmarked on the tested PC above (Vulkan build `b12977`), following settings shared by other users with the same GPU:

| Setting | Effect |
|---------|--------|
| `--spec-type draft-mtp --spec-draft-n-max 3` | Uses the draft head built into Qwen4's GGUF to predict several tokens at once: 36 → 52 tokens/s output |
| `-b 2048 -ub 2048 -fa on` | Reads the prompt in larger batches with flash attention: most of the prompt-reading gain |
| `-ngl 99 -ncmoe 32 --moe-cache-mib 2000 --moe-cache-cpu-share 0.5` | Keeps the MoE experts of 32 layers in RAM with a 2 GB GPU cache for the busiest ones |
| `-ot per_layer-token_embd=CPU --load-mode none --lazy-mode on` | Keeps the per-layer embeddings in RAM, read as needed, leaving VRAM for the experts |
| `-ctk q8_0 -ctv q8_0` (and `-ctkd`/`-ctvd` for the draft) | 8-bit context cache: room for a 131K context |
| `--spec-draft-n-ubatch 512` | A smaller batch for the draft, so it fits in 16 GB next to the model |
| `--temp 1.0 --top-p 0.95 --top-k 20 --min-p 0.0` | Qwen's recommended sampling |

Which settings a model gets:

| Model | Settings | Context |
|-------|----------|---------|
| Qwen4 on a 15-20 GB GPU | all of the above | 131072 |
| Qwen4 on other GPUs | all but the expert placement line: llama.cpp splits the model between GPU and RAM itself (untested) | 32768 |
| Qwen3.6 | `-fa on -b 2048 -ub 2048 -ctk q8_0 -ctv q8_0` (not benchmarked) | 32768 |
| Your own model | llama.cpp's defaults | 32768 |

Add your own `llama-server` options to `ExtraArgs` in the same file. They are passed after `TunedArgs`, so they override
them, and re-running the setup keeps them (`TunedArgs` is rewritten each time).

## Vision

The setup downloads the model's vision projector (`mmproj`) alongside it, so Claude Code can show the model images:
paste a screenshot (Ctrl+V) or point it at an image file. The projector runs on the CPU (`--no-mmproj-offload`), which
keeps all VRAM for the model and leaves text speed unchanged, at the cost of about 1-3 GB of RAM. Images are slower: on
the tested PC about 6 s for a small image and 25 s for a full-screen 1920×1080 screenshot, so crop when you can.

To skip it, run the setup with `-NoVision`. For a model of your own, the setup picks the repo's `mmproj` file if it has
one (F16, then BF16, then F32).

## How Claude Code is tuned for a local window

A local model has a far smaller context window than Claude, so `claude-local` sets:

- `CLAUDE_CODE_MAX_CONTEXT_TOKENS` to the server's context size (131072 or 32768, see above): otherwise Claude Code assumes 1M tokens for an unknown model and never compacts in time.
- `CLAUDE_CODE_MAX_OUTPUT_TOKENS=16384` with a context of 64K or more, `4096` below that: the auto-compact reserve is about 13K plus this value, and 4096 cut off long replies such as whole files.
- `CLAUDE_CODE_DISABLE_BUNDLED_SKILLS=1`, `--strict-mcp-config` and `--tools Bash,PowerShell,Read,Edit,Write,Glob,Grep,TaskStop,WebFetch`: cuts ~17K tokens of tool definitions to ~7K, leaving room for the actual work.
  - The shell tool is `Bash` (Git Bash) on PCs with Git for Windows and `PowerShell` otherwise; Claude Code ignores the one that doesn't exist.
  - `TaskStop` stops commands the model runs in the background, such as a dev server. `WebFetch` reads web pages, summarised by the local model.
  - Left out: `WebSearch` (it runs on Anthropic's servers, so it can't work with a local model), subagents (`Task`, ~1.5K tokens, and the server answers one request at a time), notebooks, scheduling and agent-team tools.
- `--permission-mode acceptEdits` by default: auto mode needs a Claude model as its safety classifier. Pass your own `--permission-mode` to override.

### The chat template fix

Claude Code sends some system messages in the middle of a conversation. Qwen4's own chat template accepts them, so the
Qwen4 models use the template inside their GGUF file.

Qwen3.6's built-in template rejects a system message anywhere but at the start
(`System message must be at the beginning.`). `qwen36-template-fixed.jinja` is that template with the check replaced:
later system messages are passed through. It is loaded with `--chat-template-file` for Qwen3.6 only.

With a model of your own (option 4), the setup's final test sends a mid-conversation system message, so a template that
rejects it shows up there.

### Why llama-server and not LM Studio

LM Studio works too, but its Anthropic-compatible endpoint counts cached prompt tokens twice (in both `input_tokens`
and `cache_read_input_tokens`; see [#2535](https://github.com/lmstudio-ai/lmstudio-bug-tracker/issues/2535),
[#2569](https://github.com/lmstudio-ai/lmstudio-bug-tracker/issues/2569)), so Claude Code thinks the context is about
twice as full and compacts constantly. llama-server reports the counts correctly, and the setup's final test checks this.

## Options

Pass options to the setup like this:

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/davidnoyes/claude-local/main/install.ps1))) -Model 2
```

| Option             | Default                                  | Use                                                    |
|--------------------|------------------------------------------|--------------------------------------------------------|
| `-Model X`         | asked                                    | `1`, `2` or `3` from the table above, or a Hugging Face repo (`owner/name`, `owner/name:QUANT` or its URL) |
| `-Quant Q`         | asked if the repo has several            | With your own repo: the quant to use, e.g. `Q4_K_M`    |
| `-ContextLength N` | per model, see [Speed settings](#speed-settings) | Smaller if the model fails to load on a PC with less memory |
| `-Port N`          | `8080`                                   | If something else already uses port 8080               |
| `-ModelDir PATH`   | `%USERPROFILE%\models\<owner>\<name>`    | Download the model to another drive                    |
| `-NoVision`        | vision on                                | Don't download or load the vision projector: saves ~1 GB of disk and 1-3 GB of RAM |

Extra `llama-server` options can be added to `ExtraArgs` in `%USERPROFILE%\llama.cpp\local-qwen.json`; re-running the setup keeps them.

## Uninstall

1. `Stop-LocalQwen`
2. Delete the block between `# >>> local-qwen (LocalQwenSetup) >>>` and `# <<< local-qwen (LocalQwenSetup) <<<` in your profile (`notepad $PROFILE`).
3. Delete `%USERPROFILE%\llama.cpp`, the downloaded models in `%USERPROFILE%\models` and `%USERPROFILE%\claude-local-setup`.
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

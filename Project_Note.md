# Local LLM: project note

Everything around the local model (Qwen4-35B-A3B since 2026-12-10, before that Occamy-1.0 35B-A3B, on the RTX 3050 + E-cores) lives here. Combined 2026-10-05 from four folders. One git repo at this root.

| Folder | What it is | Entry points |
|---|---|---|
| `Bridge\` | Lets Claude Code and Antigravity hand work to the local model (`local-agent` skill). | `localagent.py`, `sync.py` (re-run after editing `SKILL.md` or moving the folder) |
| `WebUI\` | Open WebUI behind a password gate for phone/LAN, open on localhost, started at boot by LocalAIHost. | `start-webui.ps1`, `authproxy.py`, `patch_frontend.py` + `greetings.txt` (opening greeting, always-visible Edit pencil) |
| `ExecGuard\` | OpenClaw plugin: gates the Discord agent's shell (double confirm for catastrophes, writes need you, read-only runs). | `index.js`, `classify.js`, `patch_discord_card.py`, `guard_check.py`, `manage.py` |
| `ContentGuard\` | OpenClaw plugin: Discord-only guardrails (18+, slurs, hate, harassment, self-harm, gore). | `index.js`, `moderate.js`, `custom-terms.txt` |

Each folder has its own `Project_Note.md` (ContentGuard's is below in this file's "Content Guard" section). Outside this folder:
- The `LocalAIHost` service (`Service\`) starts the wake proxy (`Launcher\llama-wake.py`, :8080), the OpenClaw gateway (:18789) and Open WebUI at boot, re-applies ExecGuard's Discord card patch and runs its fail-safe check. The proxy starts llama-server (:8081) through `Launcher\Start-LocalAI.ps1 -BackendOnly`. The scripts run in place from the repo (`SCRIPTS_DIR`); the old copies in `F:\!PC Scripts` are gone.
- `~\.openclaw\openclaw.json` loads both plugins from `plugins.load.paths` (`E:\Local LLM\ExecGuard`, `E:\Local LLM\ContentGuard`).
- `~\.local-agent\la.py` (shim, written by `Bridge\sync.py`) points at the Bridge folder it was run from. Moving the folder means: re-run `Bridge\sync.py`, update `LOCALAI_HOME`/`SCRIPTS_DIR` in `config.env`, update `plugins.load.paths`, re-run `Service\Install-Service.ps1`.

## How the pieces connect
`Claude/Antigravity -> Bridge -> :8080 wake proxy -> llama-server`, `Open WebUI -> :8080`, `Discord <-> OpenClaw gateway -> :8080`.
The two guards only run inside the OpenClaw gateway. ExecGuard also calls the model (:8080) to review unknown commands; ContentGuard calls it to classify every Discord message and reply (about 2 s each; measured no slowdown of the following agent turn).

## Content Guard (Discord only)
- Hooks: `before_agent_run` (inbound request -> refused before the model runs), `reply_payload_sending` and `message_sending` (outbound reply -> replaced by a notice). Only when the channel is Discord; the Web UI, the bridge and the CLI are untouched.
- Per text: (1) hard rule: sexual wording near anything minor-like is blocked with no model call; (2) a lexicon (`terms-base.txt`, 916 entries from the better-profanity wordlist, plus your `custom-terms.txt`) only *triggers* attention; (3) the local model classifies: sexual_explicit, sexual_minors, hate_slur, hate_discrimination, harassment, self_harm, graphic_violence, slur_mention, none.
- `slur_mention` (a slur quoted for information, e.g. the name of Lovecraft's cat) is allowed but the lexicon words are **masked** (`n*****`). Anything else in a block category is held back: replies become "🚫 Content guard: ...", requests get a refusal.
- Fail mode: model unreachable + lexicon hit = blocked; model unreachable + clean text = allowed.
- Config: `plugins.entries.content-guard.config` (`enabled`, `mode` always|triggered, `ownerExempt` false, `blockCategories`). Audit: `~\.openclaw\content-guard\audit.jsonl` (first 120 chars of what was held back).
- Soft layer: a "Discord content rules" section in `~\.openclaw\workspace\AGENTS.md`.
- Verified: 11 unit tests, live classifier on 16 sample texts (see results in the session notes: explicit/hate/self-harm/gore/threat flagged, code/help/history/mild swearing allowed). NOT verified end to end in Discord yet.

## Local AI Host service (2026-10-26)
`Service\` = .NET 10 Windows service `LocalAIHost`, runs as the user's account, supervises wake proxy, OpenClaw gateway, Open WebUI and authproxy, and serves the control pipe `\\.\pipe\LocalAIHost` (model load/unload/force unload/reload/ctx, restart/stop/start per process). It replaced the logon tasks "Local AI Startup", "Local AI Proxy Watchdog" and "Local WebUI Startup" (deleted 2026-10-26, XML in K:\backups\20261026-195756__localai-logon-tasks) and `Register-Tasks.ps1` (removed). At boot the model stays unloaded until a request or `model load`. Details: `Service\Project_Note.md`. "Pin GPU Preferences" stays a logon task (it writes HKCU).
- Found while building it: `llama-wake.py` takes `--listen-port`/`--backend-port`, and the old launcher never passed them, so `PROXY_PORT`/`LLAMA_PORT` in config.env had no effect on the proxy. The service passes them.
- `POST /_gate/sleep {"force": true}` now unloads even while a request runs.

## Ollama removed, official llama.cpp (2026-10-31)
llama-server now comes from the official llama.cpp release b12005, Windows CUDA 12.4 x64 (`llama-b12005-bin-win-cuda-12.4-x64.zip` + `cudart-llama-bin-win-cuda-12.4-x64.zip`), extracted flat into `%LOCALAPPDATA%\Programs\llama.cpp` (config key `LLAMA_DIR`, replaces `OLLAMA_LIB`). Ollama is uninstalled. Changes: no `GGML_BACKEND_PATH` (the backends load from the exe's folder), `--no-mmap` became `--load-mode none`, and the launcher no longer kills Ollama processes. Measured on b12005: prefill 665 tok/s at 18.7k tokens (was 520-600), generation 22 tok/s on a short prompt and 18 tok/s at 18.7k context, 5.4 GB VRAM. The older notes said ~26 tok/s generation; no A/B was run because Ollama's build was already gone, so treat the gap as unconfirmed. To upgrade: extract a newer zip pair over the folder and send `model reload`.

## Vision projector on the CPU, RX 6600 tried and dropped (2026-11-01)
- The gap above was the vision projector, not the build. With it on the 3050, generation was 25.3 / 18.5 tok/s (short / 18.7k context); without it, 29.9 / 26.3. Now `MMPROJ_GPU=false` (also the launcher default): measured 27-31 tok/s short, 23.6 tok/s at 18.7k, prompt 697 tok/s, and a 1920x1080 image (741 tokens) takes ~10 s to encode.
- RX 6600 as a second device (Vulkan backend, `--device CUDA0,Vulkan0`, `--fit-target 100,N`): a ~1.4 GB share gave 32.0 tok/s (within noise), ~3.4 GB gave 25.0 tok/s with prompt 258 tok/s, ~4.6 GB gave 16.7 tok/s with prompt 141 tok/s. The 6600 also drives the desktop (~2.5 GB in use). Not worth it; production stays CUDA-only, and the production folder has no `ggml-vulkan.dll`. The Intel iGPU shares system RAM and adds nothing.

## OpenClaw 2026.11.2 on Node 26 (2026-11-10)
- OpenClaw 2026.7.1-2 -> 2026.11.2 (npm global). It requires Node `>=24.16 <25 || >=26.1`; Node is now 26.12.1. Install with `npm install -g --allow-scripts=@google/genai,esbuild,protobufjs,openclaw openclaw@<ver>`: without `--allow-scripts`, npm 11 skips the postinstall that sets up the bundled plugins.
- The first start fails with exit code 78, "state database schema migration required (audit-events-v2)". Fix: `stop gateway` on the pipe, then `openclaw doctor --fix --yes` from a normal shell, then `start gateway`. The state DB from before the migration is in K:\backups\20261110-213643__openclaw-state-pre-migration.
- Verified: Discord connects; exec-guard, content-guard and status-reporter load (with the expected "can't verify where this plugin came from" warning for local paths); there is no `blocked because` line; the ExecGuard Discord card patch is still applied; tests pass on Node 26 (112 + 11).
- Doctor still warns: the memory search provider is "openai" with no key. That predates the upgrade and is unrelated.

## Traps (all folders)
- Do not match processes by a command-line pattern from inside a command that contains that pattern (the shell kills itself).
- The Bash tool mangles some heredocs and refuses `rm -rf` style removals: write files with the editor tools, use plain `mv` for moves.
- pip console-script `.exe` launchers embed the venv's absolute path and break when a folder moves: `WebUI\start-webui.ps1` starts Open WebUI through `venv\Scripts\python.exe -c "from open_webui import app; app()"` for that reason.
- A gateway config "restart" is deferred while an agent run is active: kill the `openclaw gateway run` processes and run `Start-LocalAI.ps1` (with the service installed: send `restart gateway` to the pipe, or `Start-LocalAI.ps1 -Restart`).

## Live status hub (2026-10-23)
`docs/status-hub.md` documents it. `Launcher\ai_hub.py` (in the wake proxy) exposes `GET /_gate/ai`, `/_gate/ai/flat` (ESP32-friendly `key=value`), `/_gate/ai/stream` (SSE) and takes `POST /_gate/event`: inference phase (prompt / generating / tool / waiting approval), live and last token speed, time taken, current tool, Bridge job step, guard state (exec / content / sandbox: checking, tripped, waiting approval, approved, denied, timed out), GPU. New folders: `StatusReporter\` (OpenClaw plugin: agent runs and tool calls; registered in `plugins.load.paths` with `hooks.allowConversationAccess`), `shared\hub.js` (fire-and-forget reporter used by the plugins). ExecGuard and ContentGuard now report their state.
- Found while wiring this: ContentGuard's `before_agent_run` (inbound Discord check) was being BLOCKED by OpenClaw 2026.7.x ("non-bundled plugins must set plugins.entries.content-guard.hooks.allowConversationAccess=true"). Set to true on 2026-10-23, so inbound filtering works again; check the gateway log for `blocked because` after any OpenClaw upgrade.
- OpenClaw build here has no `agent_start` hook (ignored); the reporter uses `before_agent_run`. `after_tool_call` did not report a tool end for `exec`, so the hub also closes a running tool when the next model call starts.

## Central config + no VBScript (2026-10-24)
- `config.env` (git-ignored; `config.env.example` is the template) holds every machine-specific value. Found via the user env var `LOCALAI_CONFIG`, else beside/above the script. Readers: `Launcher/LocalAI-Config.ps1`, `Bridge/localai_config.py`, `shared/config.js`. Parameters passed to `Start-LocalAI.ps1` still override it for one run. The wake proxy gets its values as arguments from the launcher.
- All `wscript.exe` + `.vbs` wrappers are gone (Local AI Startup, Proxy Watchdog, Local WebUI Startup, Pin GPU Preferences). Task action is `conhost.exe --headless powershell.exe -NoProfile -NonInteractive -File ...`: no console is ever created (verified MainWindowHandle=0), unlike `-WindowStyle Hidden` which flashes. Cost: conhost drops the script's exit code, so Task Scheduler "Last Run Result" is always 0; read `~/.openclaw/logs`. The old disabled task "Local AI VRAM Monitor" was deleted 2026-10-26; `launch-brave.vbs` untouched.
- A shell started before `setx LOCALAI_CONFIG` lacks the variable; the PowerShell loader also reads the user-level value from the registry, so the launcher works anyway.

## Qwen4-35B-A3B (2026-12-09, live since 2026-12-10)
- Model: SC117's abliterated GSQ-RCO IQ3_XXS (`K:\LocalLLMModels\Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-abliterated-00001-of-00002.gguf` since 2026-12-20, SHA256 checked) + its n-gram table as a second shard (`ngram\Qwen4-35B-A3B-ngram-IQ4_NL-SC117.gguf`, from SC117's UD repo) + ISTA-DASLab's `mmproj-Qwen4-35B-A3B-BF16.gguf`. Needs llama.cpp >= b12971: b12977 sits side by side in `%LOCALAPPDATA%\Programs\llama.cpp-b12977` (`LLAMA_DIR`); the old b12005 folder is unchanged for Occamy.
- New launcher keys: `MOE_PLACEMENT`, `KV_TYPE`, `UBATCH`, `MODEL_SHARDS`, `LOAD_MODE`, `OVERRIDE_TENSORS`, `LLAMA_EXTRA_ARGS` (docs/configuration.md). Qwen4 settings: cpu, q8_0, 1024 (2048 until 2026-12-19: random 70-90 tok/s prefill when the desktop's VRAM share on the 3050 grew), the n-gram shard, none, `per_layer_token_embd=CPU`.
- Result: 673 tok/s prefill at 18.1k, 19-21 tok/s generation, 5.8 GB VRAM, ~21 GB RAM (Occamy same day: 691 tok/s, 22-24 tok/s, ~16 GB). Full table in docs/launcher.md, Measured performance.
- Traps: ub 4096 overflows the card (prefill 119 tok/s); `--fit` aborts when `-ot` is set; the Q8_0 n-gram table (21.8 GB) does not fit in RAM next to the model and mmap costs ~6x prefill.
- Made production on 2026-12-10; the Occamy files were deleted from `C:\ModelCache` the same day, so going back means re-downloading them from SC117's HF repo. Unused downloads (AtomicChat IQ4_XS, ISTA-DASLab's Q8_0 n-gram table) were deleted too. `config.env.example` now carries the Qwen4 values.
- File layout (2026-12-20): every model file is in `K:\LocalLLMModels` (NVMe Dev Drive, n-gram table in `ngram\`; not under scratch/cache, so the daily cleanup leaves it). Parts of the model, the n-gram table at least, are read from the file while the model works, so the drive matters. Tried the same day: J: HDD, generation 7-13 tok/s. F: SATA SSD (Colorful SL500): cold load 3m41s and prefill ~40 tok/s on the first request, disk 100% busy at ~440 reads/s with GPU and CPU idle. K:: load 23 s.
- The alias is still `occamy-1.0-fit-quality` (OpenClaw, the Bridge and the guards ask for that name).

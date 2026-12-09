# Starts the local AI stack, once each. Safe to run repeatedly: a service that is already up is left alone
# unless -Restart. Normally the Local AI Host service (..\Service) starts everything at boot; with it installed this
# script only starts/asks the service, except -BackendOnly (the wake proxy calls that to start llama-server).
#
#   OpenClaw / Local Agent Bridge  ->  :8080 wake proxy (llama-wake.py)  ->  :8081 llama-server  (RTX 3050 + E-cores)
#   OpenClaw gateway (Discord bot) on :18789
#
# The wake proxy forwards everything to llama-server and, after -IdleUnloadMinutes without a real request,
# kills llama-server to free ~16 GB RAM + ~5.5 GB VRAM; the next request starts it again (this script with
# -BackendOnly) and waits. KV cache and prompt cache do NOT survive an unload (see llama-wake.py).
#
# Why llama-server directly instead of `ollama serve`: Ollama's runner passes -ub 512 and keeps a
# ~1.4 GB VRAM margin it will not let us shrink, and ignores LLAMA_ARG_* overrides. Measured on
# Qwen3.6-35B-A3B Q4_K_M at 10k-token prompts (04/10/2026): Ollama 217 tok/s prefill, 15% on GPU,
# 4.1 GB VRAM; llama-server -ub 4096 --fit-target 200: 597 tok/s prefill, 5.5 GB VRAM, same ~27 tok/s
# generation. Since 2026-10-31 llama-server comes from the official llama.cpp Windows CUDA 12.4 release
# (LLAMA_DIR: llama-bXXXXX-bin-win-cuda-12.4-x64.zip + cudart-llama-bin-win-cuda-12.4-x64.zip extracted
# into one folder); Ollama is gone. To upgrade: extract a newer pair over that folder.
#
# Deliberately does NOT self-elevate: UAC is off on this PC (EnableLUA=0), so everything is already
# admin, and an elevation relaunch would only create a second copy of the process.
param(
    # Every setting below defaults from config.env (central config, see config.env.example); pass a parameter to override it for one run.
    # Model files are searched in MODEL_DIRS, else <every fixed drive>:\ModelCache.
    # Swift 1.5 Qwen3.8-27B heretic (tried 2026-10-09, ~2-3 tok/s, dropped): -ModelFile Swift-1.5-Qwen3.8-27B-heretic-GSQ-RCO-IQ3_S-mtp.gguf
    #   -MmprojFile Swift-1.5-Qwen3.8-27B-heretic-mmproj-Q8_0.gguf -ModelAlias swift-1.5-27b-iq3s -ChatTemplateFile Swift-1.5-Qwen3.8-27B-heretic-chat-template.jinja
    #   -MtpDraft 2 -MmprojGpu $false -Sampling swift   (sampling: temp 1.0 top-p 0.95 top-k 20 min-p 0, no presence penalty)
    [string]$ModelFile,
    [string]$MmprojFile,   # '' = text only
    [string]$ModelAlias,
    # The model's embedded template 500s on several requests (extra system message, no user message, reasoning_effort high/minimal); the
    # patched one from the same repo accepts them. '' = use the GGUF's own template.
    [string]$ChatTemplateFile,
    [bool]$PinECores,   # pin llama-server to the 12 E-cores so the P-cores stay free for the user (-PinECores $false = any core)
    [int]$MtpDraft,   # --spec-type draft-mtp --spec-draft-n-max N (the file carries an MTP head); 0 = no speculative decoding
    # $false keeps the vision projector on the CPU (--no-mmproj-offload): frees ~0.7 GB of the 6 GB card for model layers.
    # Measured: GPU saves only ~0.4 s per image; the time is spent per image token (~15-23 ms each), so cap the tokens.
    [bool]$MmprojGpu,
    [int]$ImageMaxTokens,   # per image; 0 = model default (a 1080p screenshot is ~2000 tokens = ~49 s before the first answer token)
    [ValidateSet('occamy','swift')][string]$Sampling,
    [int]$FitTarget,   # MiB of VRAM --fit leaves free
    # fit = --fit packs as many expert tensors into VRAM as fit (Occamy default). cpu = --cpu-moe: every MoE expert
    # weight stays in system RAM, all layers (attention, shared weights) and the whole KV cache go to the GPU.
    [ValidateSet('fit','cpu')][string]$MoePlacement,
    [string]$ModelShards,     # extra GGUF shards passed with --shard, comma-separated, relative to MODEL_DIRS (Qwen4's n-gram table)
    [ValidateSet('none','mmap')][string]$LoadMode,   # none = copy every weight into RAM; mmap = page in from disk (needed for a shard too big for RAM)
    [string]$OverrideTensors, # -ot value, e.g. per_layer_token_embd=CPU; '' = none
    # -b/-ub. 4096 for Occamy; Qwen4 at 4096 overflows the 6 GB card into shared memory (prefill 119 tok/s at 18k),
    # 2048 = 673 tok/s, 1024 = 557 tok/s (2026-12-09).
    [int]$Ubatch,
    [string]$ExtraArgs,       # appended to llama-server's arguments as-is (LLAMA_EXTRA_ARGS), for experiments
    [string]$KvType,   # KV cache type for -ctk/-ctv (f16, q8_0, q4_0); '' = q8_0 (q4_0 for Swift above 64k)
    # 128k default. 256k (-Context 262144) halves generation speed on this 6 GB card (see Scripts.md), so use it
    # only on demand: .\Start-LocalAI.ps1 -Restart -Context 262144  (the Local Agent Bridge does this itself)
    [int]$Context,
    [double]$IdleUnloadMinutes,   # 0 = never unload the model
    [bool]$KeepAwake,          # hold Windows awake (no idle sleep) while the model is loaded in VRAM; released on unload
    [switch]$Restart,
    [switch]$NoGateway,   # leave the OpenClaw gateway alone (also on -Restart)
    [switch]$Warm,        # prime the prompt cache with OpenClaw's ~23k-token system prompt
    [switch]$NoModel,     # start the proxy and the gateway but do not load the model: it loads on the first real request
    [switch]$ProxyOnly,   # start just the wake proxy if :8080 is closed, never wake the model or touch the gateway
    [switch]$BackendOnly  # internal: start llama-server on :8081 and return (called by the wake proxy)
)
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LocalAI-Config.ps1')
$Cfg = Get-LocalAIConfig
function ConvertTo-Flag($v, [bool]$default) { if ($v -eq '') { $default } else { $v -notin 'false', '0', 'no', 'off' } }
if (-not $PSBoundParameters.ContainsKey('ModelFile'))         { $ModelFile = Get-Cfg $Cfg 'MODEL_FILE' }
if (-not $PSBoundParameters.ContainsKey('MmprojFile'))        { $MmprojFile = Get-Cfg $Cfg 'MMPROJ_FILE' }
if (-not $PSBoundParameters.ContainsKey('ModelAlias'))        { $ModelAlias = Get-Cfg $Cfg 'MODEL_ALIAS' 'local-model' }
if (-not $PSBoundParameters.ContainsKey('ChatTemplateFile'))  { $ChatTemplateFile = Get-Cfg $Cfg 'CHAT_TEMPLATE_FILE' }
if (-not $PSBoundParameters.ContainsKey('PinECores'))         { $PinECores = ConvertTo-Flag (Get-Cfg $Cfg 'PIN_ECORES') $true }
if (-not $PSBoundParameters.ContainsKey('MtpDraft'))          { $MtpDraft = [int](Get-Cfg $Cfg 'MTP_DRAFT' 0) }
if (-not $PSBoundParameters.ContainsKey('MmprojGpu'))         { $MmprojGpu = ConvertTo-Flag (Get-Cfg $Cfg 'MMPROJ_GPU') $false }
if (-not $PSBoundParameters.ContainsKey('ImageMaxTokens'))    { $ImageMaxTokens = [int](Get-Cfg $Cfg 'IMAGE_MAX_TOKENS' 768) }
if (-not $PSBoundParameters.ContainsKey('Sampling'))          { $Sampling = Get-Cfg $Cfg 'SAMPLING' 'occamy' }
if (-not $PSBoundParameters.ContainsKey('FitTarget'))         { $FitTarget = [int](Get-Cfg $Cfg 'FIT_TARGET' 100) }
if (-not $PSBoundParameters.ContainsKey('MoePlacement'))      { $MoePlacement = Get-Cfg $Cfg 'MOE_PLACEMENT' 'fit' }
if (-not $PSBoundParameters.ContainsKey('ModelShards'))       { $ModelShards = Get-Cfg $Cfg 'MODEL_SHARDS' '' }
if (-not $PSBoundParameters.ContainsKey('LoadMode'))          { $LoadMode = Get-Cfg $Cfg 'LOAD_MODE' 'none' }
if (-not $PSBoundParameters.ContainsKey('OverrideTensors'))   { $OverrideTensors = Get-Cfg $Cfg 'OVERRIDE_TENSORS' '' }
if (-not $PSBoundParameters.ContainsKey('Ubatch'))            { $Ubatch = [int](Get-Cfg $Cfg 'UBATCH' 4096) }
if (-not $PSBoundParameters.ContainsKey('ExtraArgs'))         { $ExtraArgs = Get-Cfg $Cfg 'LLAMA_EXTRA_ARGS' '' }
if (-not $PSBoundParameters.ContainsKey('KvType'))            { $KvType = Get-Cfg $Cfg 'KV_TYPE' '' }
if (-not $PSBoundParameters.ContainsKey('Context'))           { $Context = [int](Get-Cfg $Cfg 'CONTEXT' 131072) }
if (-not $PSBoundParameters.ContainsKey('IdleUnloadMinutes')) { $IdleUnloadMinutes = [double](Get-Cfg $Cfg 'IDLE_UNLOAD_MINUTES' 20) }
if (-not $PSBoundParameters.ContainsKey('KeepAwake'))         { $KeepAwake = ConvertTo-Flag (Get-Cfg $Cfg 'KEEP_AWAKE') $true }

# E-core affinity (Intel Core Ultra 7 265K: EfficiencyClass 0 = CPUs 2-5,10-17 = 0x3FC3C, verified via GetSystemCpuSetInformation).
# Re-verify with a new CPU, then set ECORE_MASK in config.env.
$ECoreMask   = [IntPtr][Convert]::ToInt64(((Get-Cfg $Cfg 'ECORE_MASK' '0') -replace '^0x', ''), 16)
$GpuUuid     = Get-Cfg $Cfg 'GPU_UUID'          # nvidia-smi -L
$HostAddr    = Get-Cfg $Cfg 'HOST' '127.0.0.1'
$ProxyPort   = [int](Get-Cfg $Cfg 'PROXY_PORT' 8080)    # what clients use
$LlamaPort   = [int](Get-Cfg $Cfg 'LLAMA_PORT' 8081)    # the real llama-server
$GatewayPort = [int](Get-Cfg $Cfg 'GATEWAY_PORT' 18789)
$LlamaDir    = Get-Cfg $Cfg 'LLAMA_DIR' (Join-Path $env:LOCALAPPDATA 'Programs\llama.cpp')   # llama-server.exe + ggml-cuda.dll + cudart
$LogDir      = Get-Cfg $Cfg 'LOG_DIR' (Join-Path $env:USERPROFILE '.openclaw\logs')
$LocalAIHome = Get-Cfg $Cfg 'LOCALAI_HOME'
$ProxyScript = Join-Path $PSScriptRoot 'llama-wake.py'
$ModelDirs   = @((Get-Cfg $Cfg 'MODEL_DIRS') -split ';' | Where-Object { $_ })
if (-not $ModelDirs) { $ModelDirs = @(Get-PSDrive -PSProvider FileSystem | ForEach-Object { Join-Path $_.Root 'ModelCache' }) }
$py = Get-Cfg $Cfg 'PYTHON'
if (-not $py) { $py = (Get-Command python.exe -ErrorAction SilentlyContinue).Source }
if (-not $py) { throw 'python.exe not found: set PYTHON in config.env' }
function Find-ModelFile([string]$name) {
    $ModelDirs | ForEach-Object { Join-Path $_ $name } | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}

# Raw connect, not Get-NetTCPConnection: that CIM query intermittently returns nothing for a live
# listener, which made an early version start duplicate servers.
function Test-Port($port) {
    $c = New-Object Net.Sockets.TcpClient
    try { $c.Connect($HostAddr, $port); $true } catch { $false } finally { $c.Dispose() }
}
function Stop-ByCommandLine($pattern) {
    Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match $pattern -and $_.ProcessId -ne $PID } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Wait-Backend {
    # Loading 17 GB takes a while. /health answers 503 until the model is ready.
    for ($i = 0; $i -lt 180; $i++) {
        try { if ((Invoke-WebRequest "http://${HostAddr}:$LlamaPort/health" -UseBasicParsing -TimeoutSec 2).StatusCode -eq 200) { return } } catch {}
        Start-Sleep -Seconds 2
    }
}

function Start-Backend {
    # Port already open = a llama-server is running or still loading: just wait for it.
    if (Test-Port $LlamaPort) { Wait-Backend; return }
    $exe = Join-Path $LlamaDir 'llama-server.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw "llama-server.exe not found in $LlamaDir (set LLAMA_DIR in config.env)" }

    $gguf = Find-ModelFile $ModelFile
    if (-not $gguf) { throw "Model file not found in $($ModelDirs -join '; '): $ModelFile" }
    $mmproj = $null
    if ($MmprojFile) {
        $mmproj = Find-ModelFile $MmprojFile
        if (-not $mmproj) { throw "Vision projector not found in $($ModelDirs -join '; '): $MmprojFile" }
    }

    $env:CUDA_VISIBLE_DEVICES = $GpuUuid                     # RTX 3050 only; RX 6600 / iGPU never seen
    $env:PATH = "$LlamaDir;$env:PATH"                         # cudart / cublas sit beside the exe
    # ggml loads its backends (ggml-cuda.dll, ggml-cpu-*.dll) from the exe's folder by itself; the old Ollama
    # layout needed GGML_BACKEND_PATH because CUDA lived in a cuda_v12 subfolder. Clear any inherited value.
    Remove-Item Env:GGML_BACKEND_PATH -ErrorAction SilentlyContinue

    # MTP speculative decoding (--spec-type draft-mtp --spec-draft-n-max 2) is deliberately OFF: measured
    # on this model it lifts generation 26.5 -> 31.1 tok/s but drops prompt processing 668 -> 178 tok/s,
    # a bad trade for an agent whose cold prompt is ~24k tokens.
    # -t/-tb 12 = one thread per E-core. -ub 4096 amortises streaming the CPU-resident experts over
    # PCIe per batch (512 -> 4096 is what makes prefill ~3x faster). --fit-target 200 = leave 200 MiB
    # of VRAM free instead of ~1.4 GB. --reasoning off = Qwen3.6 non-thinking mode.
    # llama-server's own --sleep-idle-seconds is NOT used: it dropped the prompt cache and crashed with a
    # CUDA error on wake (tested 04/10/2026); the wake proxy does the unloading instead.
    # Dense 27B: the KV cache competes with weights for the 6 GB card. Measured gen speed (Swift IQ3_S): 131072 ctx q8_0 KV = 2.1 tok/s,
    # 65536 q8_0 = 4.6, 131072 q4_0 = 4.55. So long contexts use a q4_0 KV cache.
    if (-not $KvType) { $KvType = if ($ModelAlias -like 'swift*' -and $Context -gt 65536) { 'q4_0' } else { 'q8_0' } }
    $args2 = @(
        '--model', "`"$gguf`"", '--alias', $ModelAlias,
        '--host', $HostAddr, '--port', $LlamaPort, '--no-webui', '-np', '1',
        '-c', $Context, '-t', 12, '-tb', 12, '-b', $Ubatch, '-ub', $Ubatch,
        '--flash-attn', 'on', '-ctk', $KvType, '-ctv', $KvType,
        '--load-mode', $LoadMode,   # none = the old --no-mmap
        '--jinja', '--reasoning', 'off',
        '--cache-ram', 6144
    )
    foreach ($sh in ($ModelShards -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        $shp = Find-ModelFile $sh
        if (-not $shp) { throw "Model shard not found in $($ModelDirs -join '; '): $sh" }
        $args2 += @('--shard', "`"$shp`"")
    }
    if ($OverrideTensors) { $args2 += @('-ot', $OverrideTensors) }
    if ($MoePlacement -eq 'cpu') { $args2 += @('--cpu-moe', '-ngl', 999, '--fit', 'off') }
    else { $args2 += @('--fit', 'on', '--fit-target', $FitTarget) }
    # Sampling: Occamy = Qwen3.6 non-thinking recommendation; Swift = its model card (thinking stays off via --reasoning off).
    if ($Sampling -eq 'swift') { $args2 += @('--temp', 1.0, '--top-p', 0.95, '--top-k', 20, '--min-p', 0) }
    else { $args2 += @('--temp', 0.7, '--top-p', 0.8, '--top-k', 20, '--min-p', 0, '--presence-penalty', 1.5) }
    if ($ChatTemplateFile) {
        $tpl = Find-ModelFile $ChatTemplateFile
        if (-not $tpl) { throw "Chat template not found in $($ModelDirs -join '; '): $ChatTemplateFile" }
        $args2 += @('--chat-template-file', "`"$tpl`"")
    }
    if ($MtpDraft -gt 0) { $args2 += @('--spec-type', 'draft-mtp', '--spec-draft-n-max', $MtpDraft) }
    if ($mmproj) { $args2 += @('--mmproj', "`"$mmproj`""); if (-not $MmprojGpu) { $args2 += '--no-mmproj-offload' }; if ($ImageMaxTokens -gt 0) { $args2 += @('--image-max-tokens', $ImageMaxTokens) } }
    if ($ExtraArgs) { $args2 += ($ExtraArgs -split '\s+' | Where-Object { $_ }) }
    $srv = Start-Process -FilePath $exe -ArgumentList $args2 -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput (Join-Path $LogDir 'llama-stdout.log') `
        -RedirectStandardError  (Join-Path $LogDir 'llama-stderr.log')
    # Launched from the Task Scheduler watchdog the process inherits BelowNormal priority (halved generation speed), so force Normal.
    $srv.PriorityClass = 'Normal'
    if ($PinECores) { $srv.ProcessorAffinity = $ECoreMask }
    Wait-Backend
}

# --- internal mode: the wake proxy asks for the backend and nothing else ------------------------
if ($BackendOnly) { Start-Backend; return }

# --- service mode: the Local AI Host service (Service\) owns the wake proxy and the gateway -----
# Starting them here as well would only make the service wait for these copies to go away.
function Send-LocalAIHost([string]$command) {
    $p = New-Object IO.Pipes.NamedPipeClientStream('.', 'LocalAIHost', [IO.Pipes.PipeDirection]::InOut)
    try {
        $p.Connect(5000)
        $w = New-Object IO.StreamWriter($p); $w.NewLine = "`n"; $w.AutoFlush = $true
        $w.WriteLine($command); (New-Object IO.StreamReader($p)).ReadLine()
    } finally { $p.Dispose() }
}
$svc = Get-Service -Name LocalAIHost -ErrorAction SilentlyContinue
if ($svc) {
    if ($svc.Status -ne 'Running') { Start-Service -Name LocalAIHost; Start-Sleep -Seconds 3 }
    if ($Restart) {
        Get-Process -Name llama-server -ErrorAction SilentlyContinue | Stop-Process -Force
        Send-LocalAIHost 'restart wake-proxy' | Out-Null
        if (-not $NoGateway) { Send-LocalAIHost 'restart gateway' | Out-Null }
        Start-Sleep -Seconds 3
    }
    for ($i = 0; $i -lt 60 -and -not (Test-Port $ProxyPort); $i++) { Start-Sleep -Seconds 1 }
    if ($ProxyOnly) { return }
    if (-not $NoModel) {
        Invoke-RestMethod -Method Post -Uri "http://${HostAddr}:$ProxyPort/_gate/ensure" -ContentType 'application/json' `
            -Body (@{ ctx = $Context } | ConvertTo-Json) -TimeoutSec 900 | Out-Null
    }
    if ($Warm -and -not $NoGateway -and -not $NoModel) {
        for ($i = 0; $i -lt 60 -and -not (Test-Port $GatewayPort); $i++) { Start-Sleep -Seconds 1 }
        & openclaw agent --agent main -m 'Reply with the single word: ready' | Out-Null
    }
    return
}

if ($Restart) {
    Get-Process -Name llama-server -ErrorAction SilentlyContinue | Stop-Process -Force
    Stop-ByCommandLine 'llama-wake\.py'
    # -NoGateway also means "leave the gateway alone" (the Local Agent Bridge swaps context size with
    # -Restart -NoGateway and must not drop the Discord bot).
    if (-not $NoGateway) { Stop-ByCommandLine 'entry\.js gateway run|openclaw\.mjs.*gateway run' }
    Start-Sleep -Seconds 3
}

# --- wake proxy on :8080 ------------------------------------------------------------------------
if (-not (Test-Port $ProxyPort)) {

    $proxyArgs = @("`"$ProxyScript`"", '--ctx', $Context, '--idle-minutes', $IdleUnloadMinutes, '--alias', $ModelAlias,
        '--launcher', "`"$PSCommandPath`"")
    if (-not $KeepAwake) { $proxyArgs += '--no-keep-awake' }
    Start-Process -FilePath $py -WindowStyle Hidden -ArgumentList $proxyArgs `
        -RedirectStandardOutput (Join-Path $LogDir 'wake-proxy.log') `
        -RedirectStandardError  (Join-Path $LogDir 'wake-proxy-err.log')
    for ($i = 0; $i -lt 30 -and -not (Test-Port $ProxyPort); $i++) { Start-Sleep -Seconds 1 }
}

if ($ProxyOnly) { return }

# --- model (blocks until llama-server is up at the right context)
if (-not $NoModel) {
Invoke-RestMethod -Method Post -Uri "http://${HostAddr}:$ProxyPort/_gate/ensure" -ContentType 'application/json' `
    -Body (@{ ctx = $Context } | ConvertTo-Json) -TimeoutSec 900 | Out-Null
}

# --- OpenClaw gateway ---------------------------------------------------------------------------
# Only one instance, ever. Racing instances fighting over Temp\openclaw\gateway.*.lock is the best
# explanation for the crash-loop breaker on 2026-08-09..13 (EPERM unlink, several PIDs in one ms).
# Re-apply the exec-guard Discord approval card patch (an OpenClaw / Discord plugin update wipes it). Idempotent, must run before the gateway starts.
if (-not $NoGateway) {
    $cardPatch = if ($LocalAIHome) { Join-Path $LocalAIHome 'ExecGuard\patch_discord_card.py' }
    if ($cardPatch -and -not (Test-Path -LiteralPath $cardPatch)) { $cardPatch = $null }
    if ($cardPatch) { & $py $cardPatch | Out-Null }
}
if (-not $NoGateway -and -not (Test-Port $GatewayPort)) {
    Start-Process -FilePath cmd.exe -ArgumentList '/c', 'openclaw gateway run' -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $LogDir 'gateway-stdout.log') `
        -RedirectStandardError  (Join-Path $LogDir 'gateway-stderr.log')
}

# exec runs in mode "full" because the exec-guard plugin is the gate. If the gateway did not load it, fall back to mode "ask".
if (-not $NoGateway) {
    $guardCheck = if ($LocalAIHome) { Join-Path $LocalAIHome 'ExecGuard\guard_check.py' }
    if ($guardCheck -and -not (Test-Path -LiteralPath $guardCheck)) { $guardCheck = $null }
    if ($guardCheck) {
        for ($i = 0; $i -lt 60 -and -not (Test-Port $GatewayPort); $i++) { Start-Sleep -Seconds 1 }
        & $py $guardCheck --wait 45 | Out-Null
    }
}

# A cold first turn re-evaluates the whole ~23k-token prompt (about a minute on this setup). One
# throwaway turn through the gateway leaves that prefix in llama-server's prompt cache.
if ($Warm -and -not $NoGateway -and -not $NoModel) {
    for ($i = 0; $i -lt 60 -and -not (Test-Port $GatewayPort); $i++) { Start-Sleep -Seconds 1 }
    & openclaw agent --agent main -m 'Reply with the single word: ready' | Out-Null
}

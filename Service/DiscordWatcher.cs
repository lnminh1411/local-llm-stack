using System.Net.Http.Json;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace LocalAIHost;

/// <summary>
/// GATEWAY_ON_DEMAND=true: a light Discord connection (this process, no Node) that stands in for the OpenClaw gateway
/// while it is down, so the gateway only runs when there is something to do.
///   - keeps the bot online (its own gateway session, presence online);
///   - while OpenClaw is not live, appends every MESSAGE_CREATE from a human to queue.jsonl, raw, in arrival order;
///   - starts the gateway on a DM, an @mention of the bot, a reply to the bot, any message in a guild or channel that
///     openclaw.json sets to requireMention:false, or a button/slash interaction
///     (interactions get an ephemeral "waking up" reply: they cannot be replayed);
///   - stops the gateway after GATEWAY_IDLE_MINUTES (default 30) without such activity, while the status hub
///     reports no agent run and no inference.
/// The DiscordCatchup OpenClaw plugin writes live.json once OpenClaw's own Discord session is ready, then replays
/// the queue through OpenClaw's Discord message handler (same allowlists, mention rules and sessions as live).
/// If this connection is down for more than a minute, or Discord rejects the token or intents, the gateway is
/// started and left running, so the bot never goes deaf.
/// </summary>
public sealed class DiscordWatcher(LocalAIConfig cfg, ManagedChild gateway, string stateDir)
{
    const int Intents = 1 | 512 | 4096 | 32768;   // GUILDS, GUILD_MESSAGES, DIRECT_MESSAGES, MESSAGE_CONTENT
    const long MaxQueueBytes = 4 << 20;
    static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(10) };

    readonly string queuePath = Path.Combine(stateDir, "queue.jsonl");
    readonly string livePath = Path.Combine(stateDir, "live.json");
    readonly TimeSpan idle = TimeSpan.FromMinutes(cfg.GetInt("GATEWAY_IDLE_MINUTES", 30));
    readonly string hub = $"http://127.0.0.1:{cfg.GetInt("PROXY_PORT", 8080)}/_gate/ai/flat";

    string token = "", botId = "";
    string? sessionId, resumeUrl;
    long? seq;
    DateTime lastActivity = DateTime.UtcNow, disconnectedSince = DateTime.UtcNow;
    volatile bool connected, fatal;

    public async Task RunAsync(CancellationToken ct)
    {
        Directory.CreateDirectory(stateDir);
        token = ReadToken();
        if (token == "") { Fallback("no Discord token in openclaw.json"); return; }
        FileLog.Write($"[discord] watcher on; gateway starts on demand, stops after {idle.TotalMinutes:0} min idle");
        _ = IdleLoopAsync(ct);
        var backoff = TimeSpan.FromSeconds(2);
        while (!ct.IsCancellationRequested && !fatal)
        {
            var started = DateTime.UtcNow;
            try { await SessionAsync(ct); }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { break; }
            catch (Exception e) { FileLog.Write($"[discord] connection lost: {e.GetType().Name}: {e.Message}"); }
            connected = false;
            if (fatal || ct.IsCancellationRequested) break;
            if (DateTime.UtcNow - started > TimeSpan.FromMinutes(5)) backoff = TimeSpan.FromSeconds(2);
            try { await Task.Delay(backoff, ct); } catch (OperationCanceledException) { break; }
            backoff = TimeSpan.FromSeconds(Math.Min(backoff.TotalSeconds * 2, 60));
        }
    }

    void Fallback(string why)
    {
        fatal = true;
        FileLog.Write($"[discord] {why}; running the gateway full time instead");
        if (gateway.IsStopped) gateway.Start();
    }

    static string ConfigPath() => Environment.GetEnvironmentVariable("OPENCLAW_CONFIG_PATH") is { Length: > 0 } p ? p
        : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".openclaw", "openclaw.json");

    // Guild and channel ids where OpenClaw answers without a mention (requireMention:false), re-read when the file changes.
    HashSet<string> openIds = [];
    DateTime openIdsStamp;

    HashSet<string> OpenIds()
    {
        try
        {
            var path = ConfigPath();
            var stamp = File.GetLastWriteTimeUtc(path);
            if (stamp == openIdsStamp) return openIds;
            var ids = new HashSet<string>();
            if (JsonNode.Parse(File.ReadAllText(path))?["channels"]?["discord"]?["guilds"] is JsonObject guilds)
                foreach (var (gid, g) in guilds)
                {
                    if (gid != "*" && g?["requireMention"]?.GetValue<bool>() == false) ids.Add(gid);
                    if (g?["channels"] is JsonObject chans)
                        foreach (var (cid, c) in chans)
                            if (c?["requireMention"]?.GetValue<bool>() == false && c?["enabled"]?.GetValue<bool>() != false) ids.Add(cid);
                }
            (openIds, openIdsStamp) = (ids, stamp);
        }
        catch (Exception e) { FileLog.Write($"[discord] cannot read guild settings: {e.Message}"); }
        return openIds;
    }

    string ReadToken()
    {
        try
        {
            var path = ConfigPath();
            var t = JsonNode.Parse(File.ReadAllText(path))?["channels"]?["discord"]?["token"]?.GetValue<string>() ?? "";
            // "${VAR}" form: resolve from the environment (never logged)
            if (t.StartsWith("${") && t.EndsWith('}')) t = Environment.GetEnvironmentVariable(t[2..^1]) ?? "";
            return t.Trim();
        }
        catch (Exception e) { FileLog.Write($"[discord] cannot read openclaw.json: {e.Message}"); return ""; }
    }

    // ---- Discord gateway session -------------------------------------------------------------------------------

    async Task SessionAsync(CancellationToken ct)
    {
        using var ws = new ClientWebSocket();
        var url = (seq != null && resumeUrl != null ? resumeUrl : "wss://gateway.discord.gg") + "/?v=10&encoding=json";
        await ws.ConnectAsync(new Uri(url), ct);
        using var sessionCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var sendLock = new SemaphoreSlim(1, 1);
        async Task Send(object o)
        {
            var bytes = JsonSerializer.SerializeToUtf8Bytes(o);
            await sendLock.WaitAsync(sessionCts.Token);
            try { await ws.SendAsync(bytes, WebSocketMessageType.Text, true, sessionCts.Token); }
            finally { sendLock.Release(); }
        }

        var buf = new byte[64 * 1024];
        var msg = new MemoryStream();
        try
        {
            while (ws.State == WebSocketState.Open)
            {
                msg.SetLength(0);
                WebSocketReceiveResult r;
                do
                {
                    r = await ws.ReceiveAsync(buf, sessionCts.Token);
                    if (r.MessageType == WebSocketMessageType.Close) { OnClose(ws.CloseStatus, ws.CloseStatusDescription); return; }
                    msg.Write(buf, 0, r.Count);
                } while (!r.EndOfMessage);

                using var doc = JsonDocument.Parse(msg.ToArray());
                var root = doc.RootElement;
                int op = root.GetProperty("op").GetInt32();
                if (root.TryGetProperty("s", out var s) && s.ValueKind == JsonValueKind.Number) seq = s.GetInt64();
                switch (op)
                {
                    case 10:   // Hello
                        var interval = root.GetProperty("d").GetProperty("heartbeat_interval").GetInt32();
                        _ = HeartbeatAsync(interval, Send, sessionCts);
                        if (sessionId != null && seq != null)
                            await Send(new { op = 6, d = new { token, session_id = sessionId, seq } });
                        else
                            await Send(new
                            {
                                op = 2,
                                d = new
                                {
                                    token, intents = Intents,
                                    properties = new { os = "windows", browser = "localaihost", device = "localaihost" },
                                    presence = new { status = "online", afk = false, since = (long?)null, activities = Array.Empty<object>() },
                                },
                            });
                        break;
                    case 0:
                        await DispatchAsync(root.GetProperty("t").GetString() ?? "", root.GetProperty("d"));
                        break;
                    case 1: await Send(new { op = 1, d = seq }); break;
                    case 7: return;   // Reconnect: resume on a new socket
                    case 9:           // Invalid session: d=true means resumable
                        if (!root.GetProperty("d").GetBoolean()) { sessionId = null; seq = null; resumeUrl = null; }
                        await Task.Delay(Random.Shared.Next(1000, 5000), ct);
                        return;
                }
            }
        }
        finally
        {
            sessionCts.Cancel();
            if (ws.State == WebSocketState.Open)
                try { await ws.CloseOutputAsync(WebSocketCloseStatus.Empty, null, CancellationToken.None); } catch { }
        }
    }

    async Task HeartbeatAsync(int intervalMs, Func<object, Task> send, CancellationTokenSource session)
    {
        try
        {
            await Task.Delay(Random.Shared.Next(intervalMs), session.Token);
            while (!session.IsCancellationRequested)
            {
                await send(new { op = 1, d = seq });
                await Task.Delay(intervalMs, session.Token);
            }
        }
        catch { }
    }

    void OnClose(WebSocketCloseStatus? status, string? why)
    {
        int code = (int)(status ?? 0);
        FileLog.Write($"[discord] closed by Discord: {code} {why}");
        if (code is 4004 or 4010 or 4011 or 4012 or 4013 or 4014) Fallback($"Discord refused the session ({code})");
        if (code is 4007 or 4009) { sessionId = null; seq = null; resumeUrl = null; }
    }

    async Task DispatchAsync(string type, JsonElement d)
    {
        switch (type)
        {
            case "READY":
                sessionId = d.GetProperty("session_id").GetString();
                resumeUrl = d.TryGetProperty("resume_gateway_url", out var ru) ? ru.GetString() : null;
                botId = d.GetProperty("user").GetProperty("id").GetString() ?? "";
                OnConnected("ready");
                break;
            case "RESUMED":
                OnConnected("resumed");
                break;
            case "MESSAGE_CREATE":
                OnMessage(d);
                break;
            case "INTERACTION_CREATE":
                await OnInteractionAsync(d);
                break;
        }
    }

    void OnConnected(string how)
    {
        connected = true;
        FileLog.Write($"[discord] session {how}; bot online");
    }

    // ---- events ------------------------------------------------------------------------------------------------

    void OnMessage(JsonElement d)
    {
        var author = d.GetProperty("author");
        if (author.GetProperty("id").GetString() == botId) return;
        if (author.TryGetProperty("bot", out var b) && b.ValueKind == JsonValueKind.True) return;

        bool trigger = !d.TryGetProperty("guild_id", out _)
            || (d.TryGetProperty("mentions", out var m) && m.EnumerateArray().Any(u => u.GetProperty("id").GetString() == botId))
            || (d.TryGetProperty("referenced_message", out var rm) && rm.ValueKind == JsonValueKind.Object
                && rm.TryGetProperty("author", out var ra) && ra.GetProperty("id").GetString() == botId)
            || OpenIds() is var open && open.Count > 0
                && ((d.TryGetProperty("channel_id", out var ch) && open.Contains(ch.GetString() ?? ""))
                    || (d.TryGetProperty("guild_id", out var gd) && open.Contains(gd.GetString() ?? "")));
        if (trigger) lastActivity = DateTime.UtcNow;
        if (IsLive()) return;

        Enqueue(d.GetRawText());
        if (trigger && gateway.IsStopped)
        {
            FileLog.Write("[discord] message for the bot while the gateway is down; starting it");
            gateway.Start();
        }
    }

    async Task OnInteractionAsync(JsonElement d)
    {
        lastActivity = DateTime.UtcNow;
        if (IsLive()) return;
        if (gateway.IsStopped) { FileLog.Write("[discord] interaction while the gateway is down; starting it"); gateway.Start(); }
        try
        {
            var id = d.GetProperty("id").GetString();
            var tok = d.GetProperty("token").GetString();
            var body = new { type = 4, data = new { content = "Waking up, try again in about 30 seconds.", flags = 64 } };
            using var resp = await Http.PostAsJsonAsync($"https://discord.com/api/v10/interactions/{id}/{tok}/callback", body);
        }
        catch (Exception e) { FileLog.Write($"[discord] interaction reply failed: {e.Message}"); }
    }

    void Enqueue(string raw)
    {
        try
        {
            var fi = new FileInfo(queuePath);
            if (fi.Exists && fi.Length > MaxQueueBytes)
            {
                var keep = File.ReadAllLines(queuePath).TakeLast(300).ToArray();
                File.WriteAllLines(queuePath, keep);
            }
            File.AppendAllText(queuePath, raw.ReplaceLineEndings(" ") + "\n");
        }
        catch (Exception e) { FileLog.Write($"[discord] queue write failed: {e.Message}"); }
    }

    /// <summary>OpenClaw's own Discord session is up: the DiscordCatchup plugin wrote live.json with the gateway's pid.</summary>
    bool IsLive()
    {
        var pid = gateway.Pid;
        if (pid == null || gateway.State != "running") return false;
        try { return JsonNode.Parse(File.ReadAllText(livePath))?["pid"]?.GetValue<int>() == pid; }
        catch { return false; }
    }

    // ---- idle stop / fail-safe -----------------------------------------------------------------------------------

    async Task IdleLoopAsync(CancellationToken ct)
    {
        int? lastPid = null;
        while (!ct.IsCancellationRequested && !fatal)
        {
            try { await Task.Delay(TimeSpan.FromSeconds(30), ct); } catch (OperationCanceledException) { return; }
            if (connected) disconnectedSince = DateTime.UtcNow;
            else if (DateTime.UtcNow - disconnectedSince > TimeSpan.FromMinutes(1) && gateway.IsStopped)
            {
                FileLog.Write("[discord] watcher offline for over a minute; starting the gateway");
                gateway.Start();
            }

            // Every new gateway process (start or restart, by anyone) restarts the idle clock.
            if (gateway.Pid is { } pid && pid != lastPid) { lastPid = pid; lastActivity = DateTime.UtcNow; }
            if (gateway.IsStopped || gateway.State != "running" || !connected || DateTime.UtcNow - lastActivity < idle) continue;
            if (await HubBusyAsync()) { continue; }
            FileLog.Write($"[discord] gateway idle for {idle.TotalMinutes:0} min; stopping it (watcher queues messages meanwhile)");
            try { File.Delete(livePath); } catch { }
            gateway.Stop();
        }
    }

    async Task<bool> HubBusyAsync()
    {
        try
        {
            var flat = await Http.GetStringAsync(hub);
            var kv = flat.Split('\n').Select(l => l.Split('=', 2)).Where(p => p.Length == 2).ToDictionary(p => p[0].Trim(), p => p[1].Trim());
            return kv.GetValueOrDefault("ai.agent") == "1"
                || kv.GetValueOrDefault("ai.phase_name") is "loading" or "prompt" or "generating" or "tool" or "waiting_approval";
        }
        catch { return false; }
    }
}

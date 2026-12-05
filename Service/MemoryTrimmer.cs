using System.Diagnostics;
using System.Runtime.InteropServices;

namespace LocalAIHost;

/// <summary>
/// Every TRIM_MINUTES (default 2, 0 = off) empties the working set of every process in the host's job except
/// those named in TRIM_SKIP (default llama-server: paging model weights out would stall the next token).
/// The gateway (Node) keeps ~1 GB resident after startup that it never touches again; Open WebUI ~650 MB.
/// Trimmed pages go to the standby list; what a process still uses faults back in (soft faults, cheap).
/// Measured 2026-12-05: whole tree 1.6-2.3 GB untrimmed, 160-260 MB with 2-min trims, brief spikes near
/// 490 MB when a full V8 GC walks the gateway's ~290 MB live heap just before the next pass.
/// </summary>
public sealed class MemoryTrimmer(LocalAIConfig cfg) : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken ct)
    {
        double minutes = double.TryParse(cfg.Get("TRIM_MINUTES", "2"), System.Globalization.CultureInfo.InvariantCulture, out var m) ? m : 2;
        if (minutes <= 0) { FileLog.Write("[trim] off (TRIM_MINUTES=0)"); return; }
        var skip = cfg.Get("TRIM_SKIP", "llama-server").Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .ToHashSet(StringComparer.OrdinalIgnoreCase);
        FileLog.Write($"[trim] every {minutes} min, skipping {string.Join(", ", skip)}");
        bool first = true;
        try { await Task.Delay(TimeSpan.FromMinutes(2), ct); } catch (OperationCanceledException) { return; }   // let the children start
        while (!ct.IsCancellationRequested)
        {
            long before = 0, after = 0;
            int count = 0;
            foreach (var id in JobObject.ProcessIds())
            {
                try
                {
                    using var p = Process.GetProcessById(id);
                    if (skip.Contains(p.ProcessName)) continue;
                    before += p.WorkingSet64;
                    if (!EmptyWorkingSet(p.Handle)) continue;
                    p.Refresh();
                    after += p.WorkingSet64;
                    count++;
                }
                catch { }   // exited, or access denied
            }
            if (first) FileLog.Write($"[trim] first pass: {count} processes, working set {before >> 20} MB -> {after >> 20} MB");
            first = false;
            try { await Task.Delay(TimeSpan.FromMinutes(minutes), ct); } catch (OperationCanceledException) { break; }
        }
    }

    [DllImport("psapi.dll", SetLastError = true)]
    static extern bool EmptyWorkingSet(IntPtr process);
}

using System.Runtime.InteropServices;

namespace LocalAIHost;

/// <summary>Puts this process in a kill-on-close job; children inherit it, so they die with the host.</summary>
static class JobObject
{
    const int JobObjectExtendedLimitInformation = 9;
    const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000;

    static IntPtr handle;   // kept open for the life of the process; closing it (on exit) kills the job

    public static void KillChildrenWithThisProcess()
    {
        handle = CreateJobObject(IntPtr.Zero, null);
        if (handle == IntPtr.Zero) { FileLog.Write($"CreateJobObject failed ({Marshal.GetLastWin32Error()})"); return; }
        var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (!SetInformationJobObject(handle, JobObjectExtendedLimitInformation, ref info, Marshal.SizeOf(info)) ||
            !AssignProcessToJobObject(handle, System.Diagnostics.Process.GetCurrentProcess().Handle))
            FileLog.Write($"job object setup failed ({Marshal.GetLastWin32Error()}); children will outlive a host crash");
    }

    /// <summary>Ids of every live process in the job: the host, its children and their descendants.</summary>
    public static int[] ProcessIds()
    {
        if (handle == IntPtr.Zero) return [];
        // JOBOBJECT_BASIC_PROCESS_ID_LIST: uint assigned, uint listed, then ULONG_PTR ids.
        int cap = 256;
        var buf = Marshal.AllocHGlobal(8 + cap * IntPtr.Size);
        try
        {
            if (!QueryInformationJobObject(handle, JobObjectBasicProcessIdList, buf, 8 + cap * IntPtr.Size, IntPtr.Zero)) return [];
            int n = Marshal.ReadInt32(buf, 4);
            var ids = new int[n];
            for (int i = 0; i < n; i++) ids[i] = (int)Marshal.ReadIntPtr(buf, 8 + i * IntPtr.Size);
            return ids;
        }
        finally { Marshal.FreeHGlobal(buf); }
    }

    const int JobObjectBasicProcessIdList = 3;

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool QueryInformationJobObject(IntPtr job, int infoClass, IntPtr info, int length, IntPtr returnLength);

    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass, SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct IO_COUNTERS { public ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes; }

    [StructLayout(LayoutKind.Sequential)]
    struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateJobObject(IntPtr attributes, string? name);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION info, int length);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
}

// Disposable x64 Windows observation probe. No station, credentials or job listener.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using System.Text.RegularExpressions;
using System.Threading;

public sealed class NoticeLab
{
    const string Spool = "winspool.drv";
    [DllImport(Spool, CharSet=CharSet.Unicode)] static extern bool OpenPrinter(string name, out IntPtr printer, ref Defaults defaults);
    [DllImport(Spool)] static extern bool ClosePrinter(IntPtr printer);
    [DllImport(Spool, CharSet=CharSet.Unicode, SetLastError=true)] static extern bool GetPrinter(IntPtr h, int level, IntPtr data, int size, out int needed);
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
    struct Document { public string Title, Output, Type; }
    [DllImport(Spool, CharSet=CharSet.Unicode)] static extern int StartDocPrinter(IntPtr h, int level, ref Document doc);
    [DllImport(Spool)] static extern bool StartPagePrinter(IntPtr h);
    [DllImport(Spool)] static extern bool WritePrinter(IntPtr h, byte[] data, int size, out int written);
    [DllImport(Spool)] static extern bool EndPagePrinter(IntPtr h);
    [DllImport(Spool)] static extern bool EndDocPrinter(IntPtr h);
    [DllImport(Spool)] static extern bool AbortPrinter(IntPtr h);
    [DllImport(Spool, CharSet=CharSet.Unicode, SetLastError=true)]
    static extern bool GetJob(IntPtr h, int id, int level, IntPtr data, int size, out int needed);

    [StructLayout(LayoutKind.Sequential)]
    struct Options { public int Version, Flags, Count; public IntPtr Types; }
    [StructLayout(LayoutKind.Sequential)]
    struct Fields { public short Type, Unused; public int A, B, Count; public IntPtr Data; }
    [DllImport(Spool)] static extern IntPtr FindFirstPrinterChangeNotification(IntPtr h, uint filter, int options, ref Options fields);
    [DllImport(Spool)] static extern bool FindNextPrinterChangeNotification(IntPtr change, out uint flags, IntPtr options, out IntPtr info);
    [DllImport(Spool)] static extern bool FreePrinterNotifyInfo(IntPtr info);
    [DllImport(Spool)] static extern bool FindClosePrinterChangeNotification(IntPtr change);
    [DllImport("kernel32.dll")] static extern int WaitForSingleObject(IntPtr h, int ms);

    public static bool Safe(string expected, string name, string port, string driver)
    {
        return Regex.IsMatch(expected, @"\AGmlyNotice[0-9a-f]{32}\z") &&
            name == expected && port == expected && driver == "Generic / Text Only";
    }
    // PRINTER_INFO_2W x64: name, port and driver must match on THIS handle.
    static int CheckVirtual(IntPtr h, string queue)
    {
        const int size = 262144;
        IntPtr p = Marshal.AllocHGlobal(size);
        try {
            int n;
            if (!GetPrinter(h, 2, p, size, out n))
                throw new IOException($"GetPrinter level=2 error={Marshal.GetLastWin32Error()} bytes={n}");
            if (n < 136 || !Safe(queue,
                Marshal.PtrToStringUni(Marshal.ReadIntPtr(p, 8)),
                Marshal.PtrToStringUni(Marshal.ReadIntPtr(p, 24)),
                Marshal.PtrToStringUni(Marshal.ReadIntPtr(p, 32)))) throw new InvalidDataException();
            // x64 PRINTER_INFO_2W: 13 pointers and 5 DWORDs precede Status.
            return Marshal.ReadInt32(p, 13 * IntPtr.Size + 5 * sizeof(int));
        } finally { Marshal.FreeHGlobal(p); }
    }

    sealed class Changes : IDisposable
    {
        readonly IntPtr handle;
        readonly NoticeLab owner;

        public Changes(IntPtr h, NoticeLab owner)
        {
            this.owner = owner;
            var fields = new Fields { Type = 1, Count = 1, Data = Marshal.AllocHGlobal(2) };
            var options = new Options { Version = 2, Count = 1, Types = Marshal.AllocHGlobal(Marshal.SizeOf(fields)) };
            try {
                Marshal.WriteInt16(fields.Data, 10); // JOB_NOTIFY_FIELD_STATUS
                Marshal.StructureToPtr(fields, options.Types, false);
                handle = FindFirstPrinterChangeNotification(h, 0xff00, 0, ref options);
                if (handle == new IntPtr(-1) || handle == IntPtr.Zero) throw new IOException();
            } finally {
                Marshal.FreeHGlobal(options.Types);
                Marshal.FreeHGlobal(fields.Data);
            }
        }

        public void Drain(int timeout)
        {
            int wait = WaitForSingleObject(handle, timeout);
            if (wait == 258) return;
            uint flags;
            IntPtr info;
            if (wait != 0 || !FindNextPrinterChangeNotification(handle, out flags, IntPtr.Zero, out info))
                throw new IOException();
            if (info == IntPtr.Zero) return;
            try {
                // PRINTER_NOTIFY_INFO x64: aligned aData starts at 16, entries are 32 bytes.
                owner.Discard(Marshal.ReadInt32(info, 4), false);
                int count = Marshal.ReadInt32(info, 8);
                if (count < 0 || count > 4096) throw new InvalidDataException();
                for (int i = 0; i < count; i++) {
                    var row = IntPtr.Add(info, 16 + i*32);
                    if (Marshal.ReadInt16(row) != 1 || Marshal.ReadInt16(row, 2) != 10) continue;
                    int id = Marshal.ReadInt32(row, 8);
                    owner.Event(id, Marshal.ReadInt32(row, 16));
                }
            } finally { FreePrinterNotifyInfo(info); }
        }

        public void Dispose() { FindClosePrinterChangeNotification(handle); }
    }

    [StructLayout(LayoutKind.Sequential)]
    struct Defaults { public IntPtr Type, Mode; public uint Access; }
    [DllImport(Spool, CharSet=CharSet.Unicode, SetLastError=true)]
    static extern bool SetPrinter(IntPtr h, int level, IntPtr data, int command);
    [DllImport(Spool, CharSet=CharSet.Unicode)]
    static extern bool SetJob(IntPtr h, int id, int level, IntPtr data, int command);

    public int Id, Expected, Bytes, Written;
    public bool Paused, Active, Complete, Removed, ActionDone, Discarded, Injected, Lost;
    public bool Printed, Adverse, PriorDeletion, Restarted, CancelAccepted;
    public bool CancelPrinted => CancelAccepted && Printed;
    volatile bool sawJob;
    bool errorPaperOrOffline;
    readonly List<int> states = new List<int>();
    public string Raw => String.Join(",", states);
    // Hypothesis under test. Never use the known intervention as input: a
    // positive result after cancellation is precisely what we need to see.
    public bool Hypothesis => Printed && !errorPaperOrOffline && !PriorDeletion;
    public bool Signal => Hypothesis && !Adverse && !Lost && !Discarded && !Injected && !Restarted;

    public void Event(int id, int flags)
    {
        if (id != Id || id <= 0) return;
        states.Add(flags);
        Printed |= (flags & 0x80) != 0;
        PriorDeletion |= !Printed && (flags & 0x104) != 0;
        errorPaperOrOffline |= (flags & (2 | 32 | 64)) != 0;
        Adverse |= errorPaperOrOffline || (flags & (1 | 512 | 1024)) != 0;
        sawJob = true;
    }

    public void Discard(int flags, bool injected)
    {
        if ((flags & 1) == 0) return;
        if (injected) Injected = true; else Discarded = true;
    }

    public bool Exercised(string scenario)
    {
        if (Id <= 0 || !Complete || !ActionDone || Expected <= 0 || Written != Expected || !sawJob) return false;
        if (scenario == "restart") return Paused && Restarted && Bytes == 0;
        if (Lost || Discarded || states.Count == 0) return false;
        bool partial = Active && Bytes > 0 && Bytes < Expected;
        switch (scenario) {
            case "cancel-paused": return CancelAccepted && Paused && Removed && Bytes == 0;
            case "cancel-transfer": return CancelAccepted && partial && Removed;
            case "drop-transfer": return partial;
            case "pause-resume": return Paused && Bytes == Expected && Removed;
            case "discard": return Injected && Bytes == Expected && Removed;
            default: return false;
        }
    }

    public string Report() =>
        $"id={Id} expected={Expected} written={Written} complete={Complete} received={Bytes} " +
        $"paused={Paused} active={Active} action={ActionDone} removed={Removed} " +
        $"discarded={Discarded} injected_discard={Injected} watch_error={Lost} " +
        $"cancel_accepted={CancelAccepted} cancel_with_printed={CancelPrinted} restarted={Restarted} " +
        $"printed_bit={Printed} adverse={Adverse} earlier_delete={PriorDeletion} " +
        $"hypothesis={Hypothesis} uninterrupted_signal={Signal} raw=[{Raw}]";

    public static bool WaitForPause(bool paused, Func<int> read, Action delay)
    {
        for (int i = 0; i <= 60; i++) {
            if (((read() & 1) != 0) == paused) return true;
            if (i < 60) delay();
        }
        return false;
    }

    void QueuePause(IntPtr h, string name, bool pause)
    {
        CheckVirtual(h, name);
        if (!SetPrinter(h, 0, IntPtr.Zero, pause ? 1 : 2))
            throw new IOException($"queue command pause={pause} error={Marshal.GetLastWin32Error()}");
        // Keep the original, four-byte level 6 read as a diagnostic, not the gate.
        IntPtr p = Marshal.AllocHGlobal(64);
        try {
            foreach (int capacity in new[] { 4, 64 }) {
                bool ok = GetPrinter(h, 6, p, capacity, out int n);
                int error = ok ? 0 : Marshal.GetLastWin32Error();
                int status = ok && n >= 4 && n <= capacity ? Marshal.ReadInt32(p) : -1;
                Console.WriteLine($"queue pause={pause} level=6 size={capacity} ok={ok} bytes={n} error={error} status={status}");
            }
        } finally { Marshal.FreeHGlobal(p); }

        int reads = 0, first = -1, last = -1;
        var clock = Stopwatch.StartNew();
        bool matched = WaitForPause(pause, () => {
            last = CheckVirtual(h, name);
            if (++reads == 1) first = last;
            return last;
        }, () => Thread.Sleep(50));
        Console.WriteLine($"queue pause={pause} level=2 first={first} last={last} reads={reads} elapsed_ms={clock.ElapsedMilliseconds}");
        if (!matched) throw new IOException("queue state did not converge");
        Paused |= pause;
    }

    void VerifyJob(IntPtr h, string name, bool inFlight)
    {
        CheckVirtual(h, name);
        IntPtr p = Marshal.AllocHGlobal(65536);
        try {
            // JOB_INFO_1W x64: JobId, pDocument, Status.
            if (!GetJob(h, Id, 1, p, 65536, out int size) || size < 60 ||
                Marshal.ReadInt32(p) != Id || Marshal.PtrToStringUni(Marshal.ReadIntPtr(p, 32)) != name)
                throw new IOException("job no longer matches");
            int flags = Marshal.ReadInt32(p, 56);
            Active = (flags & 16) != 0;
            if ((flags & 0x184) != 0 || Active != inFlight) throw new IOException("missed job window");
        } finally { Marshal.FreeHGlobal(p); }
    }

    void Receive(IntPtr h, string name, TcpListener sink, string scenario, byte[] bytes)
    {
        var time = Stopwatch.StartNew();
        while (!sink.Pending() && time.ElapsedMilliseconds < 8000) Thread.Sleep(5);
        if (!sink.Pending()) throw new IOException("no connection");
        using var client = sink.AcceptTcpClient();
        client.ReceiveTimeout = 5000;
        var buffer = new byte[65536];
        Task<bool> cancel = null;
        try {
            while (time.ElapsedMilliseconds < 12000) {
                int n;
                try { n = client.GetStream().Read(buffer, 0, buffer.Length); }
                catch (IOException e) when (cancel != null && e.InnerException is SocketException se &&
                    se.SocketErrorCode == SocketError.ConnectionReset) { break; }
                if (n == 0) break;
                if (Bytes + n > Expected || !buffer.AsSpan(0, n).SequenceEqual(bytes.AsSpan(Bytes, n)))
                    throw new IOException("wrong or repeated bytes");
                Bytes += n;
                if (cancel == null && scenario.EndsWith("-transfer", StringComparison.Ordinal)) {
                    if (scenario == "drop-transfer") {
                        VerifyJob(h, name, true);
                        client.LingerState = new LingerOption(true, 0);
                        client.Close();
                        sink.Stop();
                        ActionDone = true;
                        return;
                    }
                    // JOB_CONTROL_DELETE. Drain buffered bytes even when deletion blocks.
                    cancel = Task.Run(() => {
                        VerifyJob(h, name, true);
                        return SetJob(h, Id, 0, IntPtr.Zero, 5);
                    });
                    Thread.Sleep(100);
                }
            }
            if (time.ElapsedMilliseconds >= 12000) throw new IOException("no end of stream");
        } finally {
            // Never close the queue handle while the deletion thread is using it.
            if (cancel != null) CancelAccepted = cancel.GetAwaiter().GetResult();
        }
        ActionDone = cancel == null || CancelAccepted;
    }

    volatile bool stop;
    public void Run(string scenario, string name, TcpListener sink, Func<bool> restart)
    {
        string Env(string key) => Environment.GetEnvironmentVariable(key);
        if (!OperatingSystem.IsWindows() || IntPtr.Size != 8 || Env("GITHUB_ACTIONS") != "true" ||
            Env("GITHUB_EVENT_NAME") != "push" || Env("LAB_ENVIRONMENT") != "github-hosted" ||
            Env("GITHUB_REF") != "refs/heads/lab/m355-notices" ||
            Env("GITHUB_REPOSITORY") != "AlexSuarez9521/gourmely-print-bridge" ||
            !Safe(name, name, name, "Generic / Text Only") ||
            !((IPEndPoint)sink.LocalEndpoint).Address.Equals(IPAddress.Loopback))
            throw new InvalidOperationException("host or fixture");
        var access = new Defaults { Access = 12 }; // ADMINISTER | USE
        if (!OpenPrinter(name, out IntPtr h, ref access)) throw new IOException("open");
        try {
            CheckVirtual(h, name);
            bool hold = scenario == "cancel-paused" || scenario == "pause-resume" || scenario == "restart";
            if (hold) QueuePause(h, name, true);
            using var watch = new Changes(h, this);
            var bytes = new byte[scenario.EndsWith("-transfer", StringComparison.Ordinal) ? 16*1024*1024 : 4096];
            Expected = bytes.Length;
            // Printable synthetic bytes, with a unique prefix for each document.
            Array.Fill(bytes, (byte)'X');
            System.Text.Encoding.ASCII.GetBytes(name).CopyTo(bytes, 0);
            var doc = new Document { Title = name, Type = "RAW" };
            Id = StartDocPrinter(h, 1, ref doc);
            if (Id <= 0) throw new IOException("start");
            var reader = Task.Run(() => {
                try { while (!stop && !Discarded) watch.Drain(50); }
                catch { Lost = true; }
            });
            try {
                Complete = StartPagePrinter(h) && WritePrinter(h, bytes, Expected, out Written) &&
                    Written == Expected && EndPagePrinter(h) && EndDocPrinter(h);
                if (!Complete) { AbortPrinter(h); throw new IOException("incomplete write"); }
                if (hold) {
                    if (!SpinWait.SpinUntil(() => sawJob, 2000)) throw new IOException("no notice for held job");
                    VerifyJob(h, name, false);
                    if (sink.Pending()) throw new IOException("unexpected transfer while paused");
                }
                if (scenario == "cancel-paused") ActionDone = CancelAccepted = SetJob(h, Id, 0, IntPtr.Zero, 5);
                else if (scenario == "restart") { ActionDone = Restarted = restart(); }
                else {
                    if (hold) QueuePause(h, name, false);
                    Receive(h, name, sink, scenario, bytes);
                }
                if (scenario == "discard") Discard(1, true);
            } finally {
                Thread.Sleep(2500);
                stop = true;
                reader.GetAwaiter().GetResult();
            }
            if (scenario != "drop-transfer" && sink.Pending())
                throw new IOException("unexpected connection or retry");
        } finally { ClosePrinter(h); }
    }
}

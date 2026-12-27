// Disposable x64 Windows observation probe. No station, credentials or job listener.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.ServiceProcess;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

public sealed class VirtualProbe : ServiceBase
{
    const string Spool = "winspool.drv";
    [DllImport(Spool, CharSet=CharSet.Unicode)] static extern bool EnumPrinters(uint flags, string name, int level, IntPtr data, int size, out int needed, out int count);
    [DllImport(Spool, CharSet=CharSet.Unicode)] static extern bool OpenPrinter(string name, out IntPtr printer, IntPtr defaults);
    [DllImport(Spool)] static extern bool ClosePrinter(IntPtr printer);
    [DllImport(Spool, CharSet=CharSet.Unicode)] static extern bool GetPrinter(IntPtr h, int level, IntPtr data, int size, out int needed);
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
        return Regex.IsMatch(expected, @"\AGmlyVirtual[0-9a-f]{32}\z") &&
            name == expected && port == expected && driver == "Generic / Text Only";
    }
    public static string Marker(int index, string batch) { return "PRUEBA - NO PREPARAR " + index.ToString("00") + " " + batch + "\n"; }
    public static bool Positive(int flags) { return (flags & ~0x3000) == 0x80; }

    // Read-only lookups never return handles to the writer. Local aliases only.
    static string Inspect(string alias)
    {
        if (String.IsNullOrWhiteSpace(alias) || alias.IndexOfAny(new char[]{'\\','/',':',','}) >= 0)
            return "invalid";
        int n, count;
        EnumPrinters(6, null, 4, IntPtr.Zero, 0, out n, out count);
        if (n <= 0 || n > 16777216) return "unknown";
        IntPtr buf = Marshal.AllocHGlobal(n);
        try {
            int size = n;
            if (!EnumPrinters(6, null, 4, buf, size, out n, out count) || count > size/24)
                return "unknown";
            for (int i = 0; i < count; i++) {
                string name = Marshal.PtrToStringUni(Marshal.ReadIntPtr(buf, i*24));
                if (!String.Equals(alias, name, StringComparison.OrdinalIgnoreCase)) continue;
                IntPtr readOnly;
                if (!OpenPrinter(name, out readOnly, IntPtr.Zero)) return "visible-not-opened";
                ClosePrinter(readOnly);
                return "opened";
            }
            return "not-listed";
        } finally { Marshal.FreeHGlobal(buf); }
    }

    static void Exercise(string queue, StreamWriter output, string batch)
    {
        if (!Safe(queue, queue, queue, "Generic / Text Only")) throw new InvalidDataException();
        IntPtr h;
        if (!OpenPrinter(queue, out h, IntPtr.Zero)) throw new IOException();
        try {
            using (var watch = new Changes(h)) {
                var timer = Stopwatch.StartNew();
                var jobs = new Dictionary<int, int>();
                for (int i = 1; i <= 10; i++) {
                    CheckVirtual(h, queue);
                    var bytes = Encoding.ASCII.GetBytes(Marker(i, batch));
                    var doc = new Document { Title = batch + "-" + i, Type = "RAW" };
                    long before = timer.ElapsedMilliseconds;
                    int id = StartDocPrinter(h, 1, ref doc);
                    if (id <= 0) throw new IOException();
                    int written;
                    if (!StartPagePrinter(h) || !WritePrinter(h, bytes, bytes.Length, out written) ||
                        written != bytes.Length || !EndPagePrinter(h) || !EndDocPrinter(h)) {
                        AbortPrinter(h);
                        throw new IOException();
                    }
                    jobs.Add(id, i);
                    long after = timer.ElapsedMilliseconds;
                    output.WriteLine("job {0} id {1} write_ms {2} elapsed_ms {3} poll {4}",
                        i, id, after - before, after, Poll(h, id));
                    watch.Drain(0);
                }
                output.WriteLine("batch_ms " + timer.ElapsedMilliseconds);
                long until = timer.ElapsedMilliseconds + 2500;
                while (timer.ElapsedMilliseconds < until) watch.Drain(50);
                foreach (var job in jobs) {
                    output.WriteLine("result {0} id {1} poll {2} events {3}", job.Value, job.Key,
                        Poll(h, job.Key), watch.Result(job.Key));
                }
            }
        } finally { ClosePrinter(h); }
    }

    // PRINTER_INFO_2W x64: name, port and driver must match on THIS handle.
    static void CheckVirtual(IntPtr h, string queue)
    {
        const int size = 262144;
        IntPtr p = Marshal.AllocHGlobal(size);
        try {
            int n;
            if (!GetPrinter(h, 2, p, size, out n) || !Safe(queue,
                Marshal.PtrToStringUni(Marshal.ReadIntPtr(p, 8)),
                Marshal.PtrToStringUni(Marshal.ReadIntPtr(p, 24)),
                Marshal.PtrToStringUni(Marshal.ReadIntPtr(p, 32)))) throw new InvalidDataException();
        } finally { Marshal.FreeHGlobal(p); }
    }

    static string Poll(IntPtr h, int id)
    {
        const int size = 65536;
        IntPtr p = Marshal.AllocHGlobal(size);
        try {
            int n;
            if (!GetJob(h, id, 1, p, size, out n)) return "error-" + Marshal.GetLastWin32Error();
            // JOB_INFO_1W: six pointer fields after aligned JobId.
            if (Marshal.ReadInt32(p) != id || Marshal.ReadIntPtr(p, 48) != IntPtr.Zero) return "unknown";
            return "flags-" + Marshal.ReadInt32(p, 56);
        } finally { Marshal.FreeHGlobal(p); }
    }

    sealed class Changes : IDisposable
    {
        readonly IntPtr handle;
        readonly Dictionary<int,List<int>> seen = new Dictionary<int,List<int>>();
        bool lost;

        public Changes(IntPtr h)
        {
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
                if ((Marshal.ReadInt32(info, 4) & 1) != 0) lost = true;
                int count = Marshal.ReadInt32(info, 8);
                if (count < 0 || count > 4096) throw new InvalidDataException();
                for (int i = 0; i < count; i++) {
                    var row = IntPtr.Add(info, 16 + i*32);
                    if (Marshal.ReadInt16(row) != 1 || Marshal.ReadInt16(row, 2) != 10) continue;
                    int id = Marshal.ReadInt32(row, 8);
                    if (!seen.ContainsKey(id)) seen.Add(id, new List<int>());
                    seen[id].Add(Marshal.ReadInt32(row, 16));
                }
            } finally { FreePrinterNotifyInfo(info); }
        }

        public string Result(int id)
        {
            if (lost) return "discarded";
            if (!seen.ContainsKey(id)) return "none";
            var states = seen[id];
            return (states.Exists(Positive) ? "saw-printed:" : "no-printed:") + String.Join(",", states);
        }

        public void Dispose() { FindClosePrinterChangeNotification(handle); }
    }

    protected override void OnStart(string[] args)
    {
        if (args.Length != 4 || IntPtr.Size != 8 || Process.GetCurrentProcess().SessionId != 0 ||
            WindowsIdentity.GetCurrent().User.Value != "S-1-5-19") throw new InvalidOperationException();
        var worker = new Thread(delegate() {
            try {
                using (var socket = new TcpClient()) {
                    socket.Connect(IPAddress.Loopback, Int32.Parse(args[1]));
                    socket.ReceiveTimeout = socket.SendTimeout = 10000;
                    var stream = socket.GetStream();
                    using (var output = new StreamWriter(stream, Encoding.ASCII)) {
                        output.AutoFlush = true;
                        output.WriteLine("ready " + Process.GetCurrentProcess().Id);
                        var nonce = new byte[16];
                        for (int pos = 0; pos < nonce.Length;) {
                            int n = stream.Read(nonce, pos, nonce.Length - pos);
                            if (n == 0) return;
                            pos += n;
                        }
                        output.WriteLine("A " + Inspect(args[2]));
                        output.WriteLine("B " + Inspect(args[3]));
                        Exercise(args[0], output, BitConverter.ToString(nonce).Replace("-", ""));
                        output.WriteLine("end");
                    }
                }
            } catch (Exception) { ExitCode = 31; }
        });
        worker.IsBackground = true;
        worker.Start();
    }

    public static void Main()
    {
        Run(new VirtualProbe { ServiceName = "GmlyVirtualProbe", AutoLog = false });
    }
}

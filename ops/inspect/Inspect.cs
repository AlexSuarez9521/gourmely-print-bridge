// One-shot inspection for the x64 Windows service account. No job submission API.
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.ServiceProcess;
using System.Text;
using System.Threading;

public sealed class QueueInspector : ServiceBase
{
    [DllImport("winspool.drv", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern bool EnumPrinters(uint flags, string name, int level, IntPtr data, int size, out int needed, out int count);
    [DllImport("winspool.drv", CharSet=CharSet.Unicode)]
    static extern bool OpenPrinter(string name, out IntPtr printer, IntPtr defaults);
    [DllImport("winspool.drv")] static extern bool ClosePrinter(IntPtr printer);

    public static bool Local(string alias)
    {
        if (String.IsNullOrWhiteSpace(alias) || alias.Length > 220 || alias == "." || alias == "..") return false;
        foreach (char c in alias)
            if (Char.IsControl(c) || "\\/:,".IndexOf(c) >= 0) return false;
        return true;
    }

    static string Inspect(string alias)
    {
        if (!Local(alias)) return "invalid";
        // Level 4: local queues and the service account's connections only.
        int n, count;
        if (EnumPrinters(6, null, 4, IntPtr.Zero, 0, out n, out count))
            return count == 0 ? "not-listed" : "unknown";
        if (Marshal.GetLastWin32Error() != 122 || n <= 0 || n > 16777216) return "unknown";
        IntPtr buf = Marshal.AllocHGlobal(n);
        try {
            int size = n;
            if (!EnumPrinters(6, null, 4, buf, size, out n, out count) || count < 0 || count > size/24)
                return "unknown";
            for (int i = 0; i < count; i++) {
                // PRINTER_INFO_4W: two pointers followed by a DWORD and padding on x64.
                string name = Marshal.PtrToStringUni(Marshal.ReadIntPtr(buf, i*24));
                if (!String.Equals(name, alias, StringComparison.OrdinalIgnoreCase)) continue;
                IntPtr handle;
                if (!OpenPrinter(name, out handle, IntPtr.Zero)) return "visible-not-opened";
                return ClosePrinter(handle) ? "opened" : "unknown";
            }
            return "not-listed";
        } finally { Marshal.FreeHGlobal(buf); }
    }

    protected override void OnStart(string[] args)
    {
        if (args.Length != 2 || IntPtr.Size != 8 || Process.GetCurrentProcess().SessionId != 0 ||
            WindowsIdentity.GetCurrent().User.Value != "S-1-5-19") throw new InvalidOperationException();
        // Keep service control responsive even when a driver blocks OpenPrinter.
        var worker = new Thread(delegate() {
            try {
                string a = Inspect(args[0]);
                string b = Inspect(args[1]);
                string file = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "outcome.txt");
                File.WriteAllText(file, String.Format("{0} {1} {2}", Process.GetCurrentProcess().Id, a, b),
                    Encoding.ASCII);
            } catch (Exception) { ExitCode = 31; }
        });
        worker.IsBackground = true;
        worker.Start();
    }

    public static void Main()
    {
        Run(new QueueInspector { ServiceName = "GmlyReadProbe", AutoLog = false });
    }
}

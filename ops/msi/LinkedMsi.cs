using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

// Preflight only. MSIHANDLE is a 32-bit unsigned index even on x64.
// Open, inspect and close synchronously on the calling PowerShell thread.
public sealed class LinkedMsi : IDisposable
{
    private uint package;

    public LinkedMsi(string path)
    {
        // MSIOPENPACKAGEFLAGS_IGNOREMACHINESTATE: restricted session.
        Check("MsiOpenPackageEx", MsiOpenPackageExW(path, 1, out package));
        if (package == 0) throw new InvalidOperationException("Missing MSI package handle");
    }

    public void Dispose()
    {
        if (package == 0) return;
        Check("MsiCloseHandle(package)", MsiCloseHandle(package));
        package = 0;
    }

    public string[] ReadConditions()
    {
        var result = new List<string>();
        Read("LaunchCondition", "SELECT `Condition` FROM `LaunchCondition`",
            (row, text) => result.Add(text));
        return result.ToArray();
    }

    public Dictionary<string, int> ReadSequence()
    {
        var result = new Dictionary<string, int>(StringComparer.Ordinal);
        Read("InstallExecuteSequence", "SELECT `Action`, `Sequence` FROM `InstallExecuteSequence`",
            (row, text) => result.Add(text, MsiRecordGetInteger(row, 2)));
        return result;
    }

    public string ReadProductCode()
    {
        return ReadValue("Property", "SELECT `Value` FROM `Property` WHERE `Property` = 'ProductCode'");
    }

    public string ReadRollbackCondition()
    {
        return ReadValue("InstallExecuteSequence",
            "SELECT `Condition` FROM `InstallExecuteSequence` WHERE `Action` = 'RestartPreviousService'");
    }

    private string ReadValue(string table, string sql)
    {
        var values = new List<string>();
        Read(table, sql, (row, text) => values.Add(text));
        if (values.Count != 1 || string.IsNullOrEmpty(values[0]))
            throw new InvalidOperationException("Expected one value from " + table);
        return values[0];
    }

    private void Read(string table, string sql, Action<uint, string> consume)
    {
        uint db = MsiGetActiveDatabase(package);
        if (db == 0) throw new InvalidOperationException("MsiGetActiveDatabase: " + table);
        try
        {
            uint view;
            Check(table + ".OpenView", MsiDatabaseOpenViewW(db, sql, out view));
            try
            {
                Check(table + ".Execute", MsiViewExecute(view, 0));
                while (true)
                {
                    uint record;
                    uint status = MsiViewFetch(view, out record);
                    if (status == 259) break; // ERROR_NO_MORE_ITEMS, not an arbitrary failure.
                    Check(table + ".Fetch", status);
                    try
                    {
                        // The selected keys and conditions fit this buffer. Reject truncation.
                        var key = new StringBuilder(512);
                        uint length = (uint)key.Capacity;
                        Check(table + ".GetString", MsiRecordGetStringW(record, 1, key, ref length));
                        consume(record, key.ToString());
                    }
                    finally { MsiCloseHandle(record); }
                }
                Check(table + ".ViewClose", MsiViewClose(view));
            }
            finally { MsiCloseHandle(view); }
        }
        finally { MsiCloseHandle(db); }
    }

    public void SetProperty(string key, string value)
    {
        Check("MsiSetProperty." + key, MsiSetPropertyW(package, key, value));
    }

    public int EvaluateCondition(string condition)
    {
        int result = MsiEvaluateConditionW(package, condition);
        if (result != 0 && result != 1)
            throw new InvalidOperationException("MsiEvaluateCondition: " + result);
        return result;
    }

    private static void Check(string operation, uint status)
    {
        if (status != 0) throw new InvalidOperationException(operation + ": " + status);
    }

    [DllImport("msi.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern uint MsiOpenPackageExW(string path, uint options, out uint package);
    [DllImport("msi.dll")] private static extern uint MsiGetActiveDatabase(uint package);
    [DllImport("msi.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern uint MsiDatabaseOpenViewW(uint database, string sql, out uint view);
    [DllImport("msi.dll")] private static extern uint MsiViewExecute(uint view, uint parameters);
    [DllImport("msi.dll")] private static extern uint MsiViewFetch(uint view, out uint record);
    [DllImport("msi.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern uint MsiRecordGetStringW(uint row, uint field, StringBuilder value, ref uint size);
    [DllImport("msi.dll")] private static extern int MsiRecordGetInteger(uint row, uint field);
    [DllImport("msi.dll")] private static extern uint MsiViewClose(uint view);
    [DllImport("msi.dll")] private static extern uint MsiCloseHandle(uint handle);
    [DllImport("msi.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern uint MsiSetPropertyW(uint package, string key, string value);
    [DllImport("msi.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern int MsiEvaluateConditionW(uint package, string condition);
}

# The trial directory is pinned by the operator and private to SYSTEM and
# Administrators. Never copy the checkpoint back over live print history.
function Initialize-TrialHistory {
    if ('TrialHistory' -as [type]) { return }
    $source = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.Serialization.Json;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Text;
using System.Xml;
using Microsoft.Win32.SafeHandles;

internal sealed class Snapshot {
    internal string RootAcl, ConfigAcl;
    internal byte[] Config, Relay, Local;
}

public static class TrialHistory {
    static readonly Encoding Utf8 = new UTF8Encoding(false, true);

    static void Require(bool valid) {
        if (!valid) throw new InvalidDataException();
    }

    static XmlElement Json(string text) {
        var doc = new XmlDocument();
        using (var reader = JsonReaderWriterFactory.CreateJsonReader(Utf8.GetBytes(text), new XmlDictionaryReaderQuotas()))
            doc.Load(reader);
        Require(doc.DocumentElement.GetAttribute("type") == "object");
        return doc.DocumentElement;
    }

    static XmlElement Field(XmlElement obj, string key, string kind, bool optional) {
        var nodes = obj.SelectNodes(key);
        if (optional && nodes.Count == 0) return null;
        Require(nodes.Count == 1);
        var node = (XmlElement)nodes[0];
        if (optional && node.GetAttribute("type") == "null") return null;
        Require(node.GetAttribute("type") == kind);
        return node;
    }

    static string Text(XmlElement obj, string key) {
        var s = Field(obj, key, "string", false).InnerText;
        Require(!String.IsNullOrWhiteSpace(s));
        return s;
    }

    static long Number(XmlElement obj, string key) {
        var text = Field(obj, key, "number", false).InnerText;
        return Int64.Parse(text, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture);
    }

    struct Entry {
        public string State, Fingerprint, Error;
        public long At, Job;
    }

    static Dictionary<string, Entry> Parse(byte[] bytes, bool local) {
        var records = new Dictionary<string, Entry>(StringComparer.Ordinal);
        if (bytes == null || bytes.Length == 0) return records;
        if (local) Require(bytes[bytes.Length - 1] == 10);
        foreach (string line in Utf8.GetString(bytes).Split('\n')) {
            if (line.Length == 0 || (!local && String.IsNullOrWhiteSpace(line))) continue;
            var obj = Json(line);
            string key = Text(obj, local ? "printIntentId" : "jobId");
            var row = new Entry();
            if (local) {
                Require(Number(obj, "version") == 1 && Utf8.GetByteCount(key) <= 128);
                row.Fingerprint = Text(obj, "fingerprint");
                obj = Field(obj, "outcome", "object", true);
                if (obj != null) {
                    row.State = "done";
                    row.Job = Number(obj, "job_id");
                    Require(row.Job <= UInt32.MaxValue);
                }
            } else {
                row.At = Number(obj, "at");
                row.State = Text(obj, "state");
                Require(row.State == "claimed" || row.State == "printed" || row.State == "failed");
            }
            if (obj != null) {
                var error = Field(obj, "error", "string", true);
                if (error != null) row.Error = error.InnerText;
            }
            Entry previous;
            if (local && records.TryGetValue(key, out previous))
                Require(previous.Fingerprint == row.Fingerprint && (previous.State == null || previous.Equals(row)));
            records[key] = row;
        }
        return records;
    }

    // The only two ways in which a record may still change: a claimed job ends,
    // and a pending local print receives its outcome. Never the reverse.
    static bool Finished(Entry before, Entry after, bool local) {
        if (local) return before.State == null && before.Fingerprint == after.Fingerprint;
        return before.State == "claimed" && after.State != "claimed" && after.At >= before.At;
    }

    // Match Rust's last record per ID, 24-hour relay cutoff, and perpetual
    // local intent retention. The order and number of JSONL lines can change.
    static void Verify(byte[] before, byte[] after, bool local) {
        Require(before == null || after != null);
        var current = Parse(after, local);
        long cutoff = Native.Now() - 86400;
        foreach (var pair in Parse(before, local)) {
            if (!local && pair.Value.At < cutoff) continue;
            Entry row;
            Require(current.TryGetValue(pair.Key, out row) && (row.Equals(pair.Value) || Finished(pair.Value, row, local)));
        }
    }

    static void Write(BinaryWriter writer, byte[] bytes) {
        writer.Write(bytes == null ? -1 : bytes.Length);
        if (bytes != null) writer.Write(bytes);
    }
    static byte[] Read(BinaryReader reader) {
        int size = reader.ReadInt32();
        if (size == -1) return null;
        Require(size >= 0 && size <= reader.BaseStream.Length - reader.BaseStream.Position);
        var bytes = reader.ReadBytes(size);
        Require(size == bytes.Length);
        return bytes;
    }

    static void Same(byte[] a, byte[] b) {
        if (a == null || b == null) { Require(a == b); return; }
        Require(a.Length == b.Length);
        for (int i = 0; i < a.Length; i++) Require(a[i] == b[i]);
    }

    static void Compare(string kit, bool restored, bool fresh) {
        byte[] plain = Native.Load(kit);
        try {
            var live = Native.Read();
            using (var r = new BinaryReader(new MemoryStream(plain), Utf8)) {
                Require(r.ReadString() == "GourmelyPrint-Trial-1");
                string root = r.ReadString(), config = r.ReadString();
                if (restored) Require(root == live.RootAcl && config == live.ConfigAcl);
                Same(Read(r), live.Config);
                byte[] relay = Read(r), local = Read(r);
                Require(r.BaseStream.Position == r.BaseStream.Length);
                if (fresh) { Same(relay, live.Relay); Same(local, live.Local); }
                Verify(relay, live.Relay, false);
                Verify(local, live.Local, true);
            }
        } finally { Array.Clear(plain, 0, plain.Length); }
    }

    public static void Check(string kit, bool restored, bool unchanged) {
        try { Compare(kit, restored, unchanged); } catch { throw new InvalidDataException(); }
    }

    public static void Save(string kit) {
        try {
            var s = Native.Read();
            var settings = Json(Utf8.GetString(s.Config));
            Text(settings, "localSecret");
            Text(settings, "stationId");
            Text(settings, "stationToken");
            Parse(s.Relay, false);
            Parse(s.Local, true);
            using (var stream = new MemoryStream())
            using (var w = new BinaryWriter(stream, Utf8)) {
                w.Write("GourmelyPrint-Trial-1");
                w.Write(s.RootAcl);
                w.Write(s.ConfigAcl);
                Write(w, s.Config); Write(w, s.Relay); Write(w, s.Local);
                w.Flush();
                byte[] plain = stream.ToArray();
                try { Native.Save(kit, plain); }
                finally { Array.Clear(plain, 0, plain.Length); }
            }
            Compare(kit, true, true);
        } catch { throw new InvalidDataException(); }
    }
}

// BEGIN WINDOWS
internal static class Native {
    const string Root = @"C:\ProgramData\GourmelyPrint";
    const string Private = "D:P(A;;FA;;;SY)(A;;FA;;;BA)";
    const string Archive = "history.dpapi";

    [StructLayout(LayoutKind.Sequential)]
    struct Info {
        public uint Attributes, CreatedLo, CreatedHi, AccessLo, AccessHi, WrittenLo,
            WrittenHi, Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true, ExactSpelling=true)]
    static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security,
        uint creation, uint flags, IntPtr template);
    [StructLayout(LayoutKind.Sequential)]
    struct SecurityAttributes {
        public int Size;
        public IntPtr Descriptor;
        public int Inherit;
    }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true, ExactSpelling=true)]
    static extern SafeFileHandle CreateFileW(string path, uint access, uint share, ref SecurityAttributes security,
        uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle handle, out Info info);
    [DllImport("advapi32.dll", SetLastError=true)]
    static extern bool GetKernelObjectSecurity(SafeFileHandle handle, uint part, byte[] buffer,
        uint length, out uint needed);

    internal static long Now() { return DateTime.UtcNow.Ticks / TimeSpan.TicksPerSecond - 62135596800L; }

    // OPEN_EXISTING, OPEN_REPARSE_POINT and BACKUP_SEMANTICS. No write
    // access, no delete sharing. Permit an existing append handle on 0.1.9.
    static SafeFileHandle Pin(string path, bool directory, bool optional) {
        var handle = CreateFileW(path, directory ? 0x20080u : 0x80000000u, 3, IntPtr.Zero,
            3, 0x02200000, IntPtr.Zero);
        if (handle.IsInvalid) {
            int code = Marshal.GetLastWin32Error();
            handle.Dispose();
            if (optional && code == 2) return null;
            throw new IOException();
        }
        Info info;
        if (!GetFileInformationByHandle(handle, out info) || (info.Attributes & 0x400) != 0 ||
            ((info.Attributes & 0x10) != 0) != directory || (!directory && info.Links != 1)) {
            handle.Dispose();
            throw new IOException();
        }
        return handle;
    }

    static string Acl(SafeFileHandle handle) {
        var buffer = new byte[65536];
        uint needed;
        if (!GetKernelObjectSecurity(handle, 4, buffer, (uint)buffer.Length, out needed))
            throw new IOException();
        var descriptor = new RawSecurityDescriptor(buffer, 0);
        if (descriptor.DiscretionaryAcl == null ||
            (descriptor.ControlFlags & ControlFlags.DiscretionaryAclProtected) == 0) throw new IOException();
        return descriptor.GetSddlForm(AccessControlSections.Access);
    }

    static void CheckPrivate(SafeFileHandle handle) {
        // Windows can add the auto-inheritance bookkeeping flag despite a
        // protected DACL. Require exactly the two full-control ACEs.
        string acl = Acl(handle);
        if (acl != Private && acl != "D:PAI(A;;FA;;;SY)(A;;FA;;;BA)") throw new IOException();
    }

    static byte[] Bytes(SafeFileHandle handle, int limit) {
        if (handle == null) return null;
        using (var file = new FileStream(handle, FileAccess.Read)) {
            if (file.Length > limit) throw new IOException();
            var data = new byte[(int)file.Length];
            int offset = 0;
            while (offset < data.Length) {
                int n = file.Read(data, offset, data.Length - offset);
                if (n <= 0) throw new IOException();
                offset += n;
            }
            if (file.Length != data.Length) throw new IOException();
            return data;
        }
    }

    internal static Snapshot Read() {
        using (var parent = Pin(@"C:\ProgramData", true, false))
        using (var dir = Pin(Root, true, false))
        using (var config = Pin(Path.Combine(Root, "config.json"), false, false))
        using (var relay = Pin(Path.Combine(Root, "print-jobs.jsonl"), false, true))
        using (var local = Pin(Path.Combine(Root, "local-print-intents.jsonl"), false, true)) {
            return new Snapshot { RootAcl = Acl(dir), ConfigAcl = Acl(config),
                Config = Bytes(config, 65536), Relay = Bytes(relay, 16777216), Local = Bytes(local, 16777216) };
        }
    }

    // Set the protected DACL at creation, not through a write-only FileStream
    // after creation. Never truncate or follow an existing checkpoint.
    static SafeFileHandle CreatePrivate(string kit) {
        if (!Path.GetFullPath(kit).StartsWith(@"C:\Program Files\", StringComparison.OrdinalIgnoreCase))
            throw new IOException();
        var descriptor = new RawSecurityDescriptor(Private);
        var bytes = new byte[descriptor.BinaryLength];
        descriptor.GetBinaryForm(bytes, 0);
        var pinned = GCHandle.Alloc(bytes, GCHandleType.Pinned);
        try {
            var attributes = new SecurityAttributes {
                Size = Marshal.SizeOf(typeof(SecurityAttributes)),
                Descriptor = pinned.AddrOfPinnedObject(), Inherit = 0
            };
            return CreateFileW(Path.Combine(kit, Archive), 0x40020000, 0, ref attributes,
                (uint)FileMode.CreateNew, 0x80000000, IntPtr.Zero);
        } finally { pinned.Free(); }
    }

    internal static void Save(string kit, byte[] plain) {
        // SYSTEM must be able to verify the snapshot after an offline restart.
        // Machine DPAPI alone does not exclude other local users. Protect the
        // new file before writing any bytes, inside the already pinned kit.
        byte[] sealedData = ProtectedData.Protect(plain, null, DataProtectionScope.LocalMachine);
        using (var handle = CreatePrivate(kit)) {
            if (handle.IsInvalid) throw new IOException();
            CheckPrivate(handle);
            using (var file = new FileStream(handle, FileAccess.Write)) {
                file.Write(sealedData, 0, sealedData.Length);
                file.Flush(true);
            }
        }
    }

    internal static byte[] Load(string kit) {
        using (var file = Pin(Path.Combine(kit, Archive), false, false)) {
            CheckPrivate(file);
            return ProtectedData.Unprotect(Bytes(file, 35651584), null, DataProtectionScope.LocalMachine);
        }
    }
}
// END WINDOWS
'@
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        Add-Type -TypeDefinition $source -ReferencedAssemblies System.dll,System.Core.dll,System.Xml.dll,System.Runtime.Serialization.dll,System.Security.dll -ErrorAction Stop
    } else {
        $refs = @([IO.Directory]::GetFiles((Join-Path $PSHOME 'ref'), '*.dll')) + [Security.Cryptography.ProtectedData].Assembly.Location
        Add-Type -TypeDefinition $source -ReferencedAssemblies $refs -ErrorAction Stop
    }
}

function Save-TrialHistory {
    try {
        Initialize-TrialHistory
        [TrialHistory]::Save([string]$PSScriptRoot)
    } catch { throw 'Trial backup failed. Do not switch versions.' }
}

function Assert-TrialHistory {
    [CmdletBinding()]param([switch]$Restored,[switch]$Unchanged)
    try {
        Initialize-TrialHistory
        [TrialHistory]::Check([string]$PSScriptRoot,$Restored.IsPresent,$Unchanged.IsPresent)
    } catch { throw 'Trial pairing, history or access check failed.' }
}

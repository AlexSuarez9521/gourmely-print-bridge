# Private supervised-trial helpers. No work until the operator calls a step.
function Initialize-TrialChannel {
    if ('TrialChannel' -as [type]) { return }
    $source = @'
using System;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Runtime.InteropServices;
using System.Runtime.Serialization.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Xml;

public sealed class TrialChannel : IDisposable {
    readonly TcpClient tcp = new TcpClient(AddressFamily.InterNetwork);
    readonly SslStream tls;
    const string Host = "localhost.gourmelyhub.busticco.com:8181";
    public int Port { get { return ((IPEndPoint)tcp.Client.LocalEndPoint).Port; } }
    public TrialChannel() {
        try {
            tcp.Connect(IPAddress.Loopback, 8181);
            tls = new SslStream(tcp.GetStream(), false);
            tls.ReadTimeout = tls.WriteTimeout = 15000;
            tls.AuthenticateAsClient("localhost.gourmelyhub.busticco.com");
        } catch { Dispose(); throw new IOException(); }
    }
    public void Dispose() {
        try { if (tls != null) tls.Dispose(); } finally { tcp.Close(); }
    }
    // Strict JSON types, no automatic string coercions. Keep both the config
    // and the unfiltered responses out of PowerShell and its error history.
    static XmlElement Json(string text) {
        try {
            var doc = new XmlDocument();
            using (var reader = JsonReaderWriterFactory.CreateJsonReader(Encoding.UTF8.GetBytes(text), new XmlDictionaryReaderQuotas()))
                doc.Load(reader);
            return doc.DocumentElement;
        } catch { throw new InvalidDataException(); }
    }
    static XmlElement Field(XmlElement obj, string key, string kind) {
        var nodes = obj.SelectNodes(key);
        var value = nodes.Count == 1 ? nodes[0] as XmlElement : null;
        if (value == null || value.GetAttribute("type") != kind) throw new InvalidDataException();
        return value;
    }
    static bool Flag(XmlElement obj, string key) {
        return Field(obj, key, "boolean").InnerText == "true";
    }
    public sealed class Summary {
        public string Version;
        public bool Paired, Connected, HistoryOk;
    }
    public static Summary ReadHealth(string body) {
        var doc = Json(body);
        var relay = Field(doc, "relay", "object");
        var version = Field(doc, "version", "string").InnerText;
        if (!Flag(doc, "ok") || !Regex.IsMatch(version, @"\A0\.2\.[0-9]{1,4}\z")) throw new InvalidDataException();
        Field(doc, "configuration_security", "null");
        return new Summary {
            Version = version, Paired = Flag(relay, "paired"), Connected = Flag(relay, "connected"),
            HistoryOk = Flag(Field(doc, "local_print_intents", "object"), "ok") &&
                relay.SelectNodes("ledger_recovered").Count == 1 &&
                ((XmlElement)relay["ledger_recovered"]).GetAttribute("type") == "null"
        };
    }
    public static bool ReadQueues(string body) {
        int front = 0, kitchen = 0;
        foreach (XmlElement item in Field(Json(body), "printers", "array").ChildNodes) {
            var name = Field(item, "name", "string").InnerText;
            if (name != "CAJA" && name != "cocina") continue;
            if (!Flag(item, "canOpen")) throw new InvalidDataException();
            Field(item, "error", "null");
            if (name == "CAJA") front++; else kitchen++;
        }
        if (front != 1 || kitchen != 1) throw new InvalidDataException();
        return true;
    }
    public static bool ReadAck(string body, string id, string intent) {
        var ack = Json(body);
        if (!Flag(ack, "ok") || Field(ack, "jobId", "number").InnerText != "0" ||
            Field(ack, "id", "string").InnerText != id ||
            Field(ack, "printIntentId", "string").InnerText != intent) throw new InvalidDataException();
        return true;
    }
    static string Intent(int number, Guid trial) {
        if ((number != 1 && number != 2) || trial == Guid.Empty) throw new InvalidDataException();
        return "trial-" + trial.ToString("N") + "-" + number;
    }
    public static string Ticket(int number, Guid trial, string id) {
        string text = "\u001b@PRUEBA - NO PREPARAR " + number + new string('\n', 8) + "\u001dV\u0001";
        var data = Convert.ToBase64String(Encoding.ASCII.GetBytes(text));
        return "{\"op\":\"print\",\"printer\":\"CAJA\",\"id\":\"" + id +
               "\",\"printIntentId\":\"" + Intent(number, trial) + "\",\"data\":\"" + data + "\"}";
    }
    static string Secret() {
        const string path = @"C:\ProgramData\GourmelyPrint\config.json";
        var file = new FileInfo(path);
        if (file.Length > 65536 || ((file.Attributes | file.Directory.Attributes) & FileAttributes.ReparsePoint) != 0)
            throw new InvalidDataException();
        string value = Field(Json(File.ReadAllText(path)), "localSecret", "string").InnerText;
        if (!Regex.IsMatch(value, @"\A[A-Za-z0-9_-]{32,128}\z")) throw new InvalidDataException();
        return value;
    }
    // The stream is already pinned and authenticated. Do not hand the URL
    // to a second DNS lookup, a proxy or an HTTP redirect handler.
    string Header(string request, int status) {
        byte[] bytes = Encoding.ASCII.GetBytes(request + "Host: " + Host + "\r\n\r\n");
        tls.Write(bytes, 0, bytes.Length);
        var header = new StringBuilder();
        while (header.Length < 16384) {
            int b = tls.ReadByte();
            if (b < 0) break;
            header.Append((char)b);
            if (b != 10) continue;
            string text = header.ToString();
            if (!text.EndsWith("\r\n\r\n", StringComparison.Ordinal)) continue;
            if (!text.StartsWith("HTTP/1.1 " + status + " ", StringComparison.Ordinal)) break;
            return text;
        }
        throw new InvalidDataException();
    }
    static string One(string header, string key) {
        var hits = Regex.Matches(header, "^" + key + @":[ \t]*([^\r\n]+)\r$", RegexOptions.IgnoreCase | RegexOptions.Multiline);
        if (hits.Count != 1) throw new InvalidDataException();
        return hits[0].Groups[1].Value.Trim();
    }
    string Response(string request) {
        var header = Header(request + "Connection: close\r\n", 200);
        int size = Int32.Parse(One(header, "Content-Length"));
        if (size <= 0 || size > 131072) throw new InvalidDataException();
        byte[] body = new byte[size];
        for (int offset = 0; offset < size;) {
            int n = tls.Read(body, offset, size - offset);
            if (n == 0) throw new EndOfStreamException();
            offset += n;
        }
        return new UTF8Encoding(false, true).GetString(body);
    }
    bool Print(int number, Guid trial) {
        string id = Guid.NewGuid().ToString("N");
        string body = Ticket(number, trial, id);
        byte[] nonce = new byte[16];
        using (var random = RandomNumberGenerator.Create()) random.GetBytes(nonce);
        string key = Convert.ToBase64String(nonce);
        string header = Header("GET /print HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
            "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: " + key +
            "\r\nX-Gourmelyprint-token: " + Secret() + "\r\n", 101);
        using (var hash = SHA1.Create()) {
            byte[] challenge = Encoding.ASCII.GetBytes(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
            if (One(header,"Sec-WebSocket-Accept") != Convert.ToBase64String(hash.ComputeHash(challenge)) ||
                !One(header,"Connection").Equals("Upgrade", StringComparison.OrdinalIgnoreCase) ||
                !One(header,"Upgrade").Equals("websocket", StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException();
        }
        using (var timeout = new CancellationTokenSource(15000))
        using (var socket = WebSocket.CreateClientWebSocket(tls, null, 8192, 8192, Timeout.InfiniteTimeSpan,
                                                            false, WebSocket.CreateClientBuffer(8192, 8192))) {
            socket.SendAsync(new ArraySegment<byte>(Encoding.UTF8.GetBytes(body)), WebSocketMessageType.Text,
                true, timeout.Token).GetAwaiter().GetResult();
            return ReceiveAck(socket, timeout.Token, id, Intent(number, trial));
        }
    }
    public static bool ReceiveAck(WebSocket socket, CancellationToken token, string id, string intent) {
        const int limit = 8192;
        // One extra byte permits a final empty continuation at the limit.
        var reply = new byte[limit + 1];
        int used = 0;
        while (true) {
            token.ThrowIfCancellationRequested();
            var remaining = new ArraySegment<byte>(reply, used, reply.Length - used);
            var frame = socket.ReceiveAsync(remaining, token).GetAwaiter().GetResult();
            used += frame.Count;
            if (frame.MessageType != WebSocketMessageType.Text || used > limit)
                throw new InvalidDataException();
            if (frame.EndOfMessage)
                return ReadAck(new UTF8Encoding(false, true).GetString(reply, 0, used), id, intent);
        }
    }
    public object Exchange(string route, int number, Guid trial) {
        try {
            if (route == "/health") return ReadHealth(Response("GET /health HTTP/1.1\r\n"));
            if (route == "/printers/access") return ReadQueues(Response(
                "POST /printers/access HTTP/1.1\r\nContent-Length: 0\r\nAuthorization: Bearer " + Secret() + "\r\n"));
            if (route == "/print") return Print(number, trial);
        } catch { }
        throw new InvalidDataException();
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Session { public int Id; public IntPtr Name; public int State; }
    [DllImport("wtsapi32.dll")]
    static extern bool WTSEnumerateSessionsW(IntPtr server, int reserved, int version, out IntPtr rows, out int count);
    [DllImport("wtsapi32.dll")]
    static extern bool WTSQuerySessionInformationW(IntPtr server, int id, int field, out IntPtr user, out int bytes);
    [DllImport("wtsapi32.dll")]
    static extern void WTSFreeMemory(IntPtr pointer);
    public static bool HasUser() {
        IntPtr rows;
        int count;
        if (!WTSEnumerateSessionsW(IntPtr.Zero, 0, 1, out rows, out count)) throw new IOException();
        try {
            bool checkedSession = false;
            for (int i = 0; i < count; ++i) {
                IntPtr p = IntPtr.Add(rows, i * Marshal.SizeOf(typeof(Session)));
                var session = (Session)Marshal.PtrToStructure(p, typeof(Session));
                if (session.Id == 0 || session.State == 6) continue; // Services and listeners
                IntPtr name;
                int bytes;
                if (!WTSQuerySessionInformationW(IntPtr.Zero, session.Id, 5, out name, out bytes)) throw new IOException();
                try {
                    if (name == IntPtr.Zero || bytes < 2) throw new IOException();
                    if (!String.IsNullOrEmpty(Marshal.PtrToStringUni(name))) return true;
                    checkedSession = true;
                } finally { WTSFreeMemory(name); }
            }
            if (!checkedSession) throw new IOException();
            return false;
        } finally { WTSFreeMemory(rows); }
    }
}
'@
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        Add-Type -TypeDefinition $source -ReferencedAssemblies System.dll,System.Core.dll,System.Xml.dll,System.Runtime.Serialization.dll -ErrorAction Stop
    } else { Add-Type -TypeDefinition $source -ErrorAction Stop }
}

function Get-TrialOwner {
    $expected = 'C:\Program Files\GourmelyPrint Bridge\print-bridge.exe'
    $service = @(Get-CimInstance Win32_Service -Filter "Name='GourmelyPrint'" -ErrorAction Stop)
    $listener = @(Get-NetTCPConnection -State Listen -LocalPort 8181 -ErrorAction Stop)
    if ($service.Count -ne 1 -or $listener.Count -ne 1 -or $service[0].State -ne 'Running' -or
        $service[0].PathName -ne ('"' + $expected + '" --service') -or
        $service[0].StartName -ne 'NT SERVICE\GourmelyPrint' -or $service[0].ProcessId -le 0 -or
        $listener[0].LocalAddress -ne '127.0.0.1') { throw 'Identity' }
    $manager = $service[0].ProcessId
    $worker = $listener[0].OwningProcess
    # Only the immutable MSI engine is eligible here, not a downloaded slot.
    $images = @(Get-CimInstance Win32_Process -Filter "Name='print-bridge.exe' OR Name='engine-a.exe' OR Name='engine-b.exe'" -ErrorAction Stop)
    $controller = @($images | Where-Object ProcessId -eq $manager)
    $child = @($images | Where-Object ProcessId -eq $worker)
    if ($worker -le 0 -or $worker -eq $manager -or $images.Count -ne 2 -or
        $controller.Count -ne 1 -or $child.Count -ne 1 -or $child[0].ParentProcessId -ne $manager -or
        $controller[0].CommandLine -ne $service[0].PathName -or
        $child[0].CommandLine -notin @(('"' + $expected + '" --engine'), ('"' + $expected + '" "--engine"'))) {
        throw 'Worker'
    }
    foreach ($image in $images) {
        if ($image.SessionId -ne 0 -or $image.ExecutablePath -ne $expected) { throw 'Location' }
        $account = Invoke-CimMethod -InputObject $image -MethodName GetOwner -ErrorAction Stop
        if ($account.ReturnValue -ne 0 -or $account.Domain -ne 'NT SERVICE' -or $account.User -ne 'GourmelyPrint') { throw 'Account' }
    }
    return $worker
}

function New-TrialTransport { [TrialChannel]::new() }

function Invoke-TrialCall {
    [CmdletBinding()]
    param([ValidateSet('/health','/printers/access','/print')][string]$Route, [int]$Number = 0, [guid]$TrialId = [guid]::Empty)
    try {
        $ErrorActionPreference = 'Stop'
        Initialize-TrialChannel
        $worker = Get-TrialOwner
        $wire = New-TrialTransport
        try {
            $peer = @(Get-NetTCPConnection -State Established -LocalPort 8181 -RemotePort $wire.Port -ErrorAction Stop)
            if ($peer.Count -ne 1 -or $peer[0].LocalAddress -ne '127.0.0.1' -or $peer[0].RemoteAddress -ne '127.0.0.1' -or
                $peer[0].RemotePort -ne $wire.Port -or $peer[0].OwningProcess -ne $worker -or (Get-TrialOwner) -ne $worker) { throw 'Peer' }
            $result = $wire.Exchange($Route, $Number, $TrialId)
            if ($Route -ceq '/health') {
                return [pscustomobject]@{ Version=$result.Version; Connected=$result.Connected; Paired=$result.Paired
                    HistoryOk=$result.HistoryOk; ProcessId=$worker }
            }
            if ($result -isnot [bool] -or !$result) { throw 'Reply' }
            return $true
        } finally { $wire.Dispose() }
    } catch { throw 'Trial channel failed. Do not retry a paper.' }
}

function Get-TrialHealth { [CmdletBinding()]param() Invoke-TrialCall -Route '/health' }
function Test-TrialQueues { [CmdletBinding()]param() Invoke-TrialCall -Route '/printers/access' }
function Send-TrialPaper {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('1','2')][string]$Number, [Parameter(Mandatory)][guid]$TrialId)
    if ($TrialId -eq [guid]::Empty) { throw 'Missing trial identifier' }
    Invoke-TrialCall -Route '/print' -Number $Number -TrialId $TrialId
}

function Test-TrialSession { [TrialChannel]::HasUser() }
function Get-TrialBootWitness {
    [CmdletBinding()]param()
    try {
        Initialize-TrialChannel
        $os = @(Get-CimInstance Win32_OperatingSystem -ErrorAction Stop)
        $machine = @(Get-CimInstance Win32_ComputerSystem -ErrorAction Stop)
        $interactive = Test-TrialSession
        if ($os.Count -ne 1 -or $os[0].LastBootUpTime -isnot [datetime] -or
            $os[0].LastBootUpTime.ToUniversalTime() -gt [datetime]::UtcNow -or $machine.Count -ne 1 -or
            !$machine[0].PSObject.Properties['UserName'] -or $interactive -isnot [bool]) { throw 'Missing witness' }
        [pscustomobject]@{ BootUtc=$os[0].LastBootUpTime.ToUniversalTime()
            NoInteractiveUser=(!$interactive -and !$machine[0].UserName) }
    } catch { throw 'Unable to confirm Windows boot and session state.' }
}

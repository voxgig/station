// station-attach.md §8: a fake proxy that speaks the wire and records what
// it is sent, so each case can read the wire back, and an SDK in miniature
// bound to the station as the generated feature binds it.
// java/test/com/voxgig/station/AttachKit.java is the kit these port.

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

using Voxgig.Sekreto;
using Voxgig.Station;

internal static partial class Program
{
    private const string AttachToken = "token-attach-5f1e2d3c4b5a6978";
    private const string AttachValue = "sk_live_attach_1";

    private static readonly List<Action> cleanups = new List<Action>();
    private static string suiteHome;
    private static int skipcount;

    private sealed class SkipCase : Exception
    {
        public SkipCase(string why) : base(why)
        {
        }
    }

    private static void Cleanup(Action fn)
    {
        cleanups.Add(fn);
    }

    // Each case ends with the suite's own home and no proxy URL, however it ends.
    private static void EndCase()
    {
        for (int at = cleanups.Count - 1; 0 <= at; at--)
        {
            try
            {
                cleanups[at]();
            }
            catch (Exception)
            {
            }
        }
        cleanups.Clear();
        Environment.SetEnvironmentVariable("HOME", suiteHome);
        Environment.SetEnvironmentVariable("VOXGIG_STATION_URL", null);
    }

    private static string TempFolder(string prefix)
    {
        string folder = Path.Combine(Path.GetTempPath(), prefix + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        return folder;
    }

    private static void Remove(string folder)
    {
        try
        {
            Directory.Delete(folder, true);
        }
        catch (Exception)
        {
        }
    }

    /// <summary>A home of the case's own, holding the token when one is given.</summary>
    private static string WithToken(string token)
    {
        string home = TempFolder("station-attach-");
        Cleanup(() => Remove(home));
        if (!string.IsNullOrEmpty(token))
        {
            WriteToken(home, token);
        }
        Environment.SetEnvironmentVariable("HOME", home);
        return home;
    }

    private static void WriteToken(string home, string token)
    {
        string folder = Path.Combine(home, ".voxgig", "station");
        Directory.CreateDirectory(folder);
        File.WriteAllBytes(Path.Combine(folder, "token"), Encoding.UTF8.GetBytes(token + "\n"));
    }

    private static FakeProxy Fake(Action<FakeProxy> setup)
    {
        var fake = new FakeProxy();
        setup?.Invoke(fake);
        fake.Start();
        Cleanup(fake.Stop);
        return fake;
    }

    private static Station AttachStation(string proxy, string folder, string value,
        Dictionary<string, object> sdk)
    {
        var profile = Map("secrets", Map("providers", Vals(
            Map("kind", "memory", "values", Map("ACME_APIKEY", value ?? AttachValue)))));
        if (null != sdk)
        {
            profile["sdk"] = sdk;
        }
        var opts = Map("config", Map("station", 1, "profiles", Map("default", profile)));
        if (null != proxy)
        {
            opts["proxy"] = proxy;
        }
        if (null != folder)
        {
            opts["folder"] = folder;
        }
        var st = new Station(opts);
        Cleanup(st.Close);
        return st;
    }

    // --- assertions ---

    private static string Shown(object value)
    {
        return value is string text ? text : Attach.JsonText(value);
    }

    private static void Eq(object got, object want, string what)
    {
        if (Shown(got) != Shown(want))
        {
            throw new InvalidOperationException("station: check failed: " + what
                + "\n  got:  " + Shown(got) + "\n  want: " + Shown(want));
        }
    }

    private static void Until(string what, int ms, Func<bool> met)
    {
        DateTime end = DateTime.UtcNow.AddMilliseconds(ms);
        while (!met())
        {
            if (DateTime.UtcNow > end)
            {
                throw new InvalidOperationException("station: check failed: " + what
                    + ": not met in " + ms + "ms");
            }
            Thread.Sleep(10);
        }
    }

    private static void Pause(int ms)
    {
        Thread.Sleep(ms);
    }

    private static string HmacHex(string key, string text)
    {
        return Convert.ToHexString(HMACSHA256.HashData(Encoding.UTF8.GetBytes(key),
            Encoding.UTF8.GetBytes(text))).ToLowerInvariant();
    }

    private static string WireFailure(string code, string message)
    {
        return Attach.JsonText(Map("error", Map("code", code, "message", message)));
    }

    // --- the fake proxy ---

    private sealed class Seen
    {
        public readonly string Method;
        public readonly string Path;
        public readonly string Query;
        public readonly List<string[]> Pairs;
        public readonly string Body;

        public Seen(string method, string path, string query, List<string[]> pairs, string body)
        {
            Method = method;
            Path = path;
            Query = query;
            Pairs = pairs;
            Body = body;
        }

        public string Get(string name)
        {
            return Values(name).FirstOrDefault();
        }

        public List<string> Values(string name)
        {
            return Pairs.Where(pair => string.Equals(pair[0], name, StringComparison.OrdinalIgnoreCase))
                .Select(pair => pair[1]).ToList();
        }
    }

    private sealed class Reply
    {
        public readonly int Status;
        public readonly List<string[]> Pairs;
        public readonly byte[] Body;

        public Reply(int status, List<string[]> pairs, byte[] body)
        {
            Status = status;
            Pairs = pairs;
            Body = body;
        }
    }

    /// <summary>The status, the body, then header names and values in turn.</summary>
    private static Reply ReplyWith(int status, string body, params string[] pairs)
    {
        return ReplyWith(status, Encoding.UTF8.GetBytes(body), pairs);
    }

    private static Reply ReplyWith(int status, byte[] body, params string[] pairs)
    {
        var list = new List<string[]>();
        for (int at = 0; at + 1 < pairs.Length; at += 2)
        {
            list.Add(new[] { pairs[at], pairs[at + 1] });
        }
        return new Reply(status, list, body);
    }

    // Proof is good (the default), none, wrong or latin1. A path in Stall never ends its
    // body, in Trickle sends it a byte at a time, in CutShort ends it early with its
    // connection, and in Silent is never answered. Hold names forwards, counted from 1,
    // never answered. Closes ends each connection after its answer, else the client ends
    // it. Register and Events answer the nth call: a null Reply or 200 is the usual.
    // Delay gives the milliseconds to wait before answering a request, from its path, its
    // body and its count on that path from 1; a stop cuts the wait short. Policy answers a
    // long-poll, from its instance, the version it holds from and its count from 1: a
    // version, a status, a cut, or null, which holds it until it is cut.
    private sealed class FakeProxy
    {
        public string Proof = "good";
        public Func<int, Dictionary<string, object>> Binding;
        public Func<Dictionary<string, object>, Seen, int, Reply> Forward;
        public Func<int, Reply> Register;
        public Func<int, int> Events;
        public Func<string, string, int, int> Delay;
        public Func<string, double, int, Dictionary<string, object>> Policy;
        public readonly HashSet<string> Stall = new HashSet<string>();
        public readonly HashSet<string> Trickle = new HashSet<string>();
        public readonly HashSet<string> CutShort = new HashSet<string>();
        public readonly HashSet<string> Silent = new HashSet<string>();
        public readonly HashSet<int> Hold = new HashSet<int>();
        public bool Closes;
        public IPAddress Host = IPAddress.Loopback;
        public int Port;
        public string Url;

        private readonly object mu = new object();
        private readonly List<Seen> seen = new List<Seen>();
        private readonly Dictionary<string, int> counts = new Dictionary<string, int>();
        private readonly List<string> cut = new List<string>();
        private readonly HashSet<Socket> conns = new HashSet<Socket>();
        private readonly ManualResetEventSlim released = new ManualResetEventSlim(false);
        private readonly ManualResetEventSlim stopping = new ManualResetEventSlim(false);
        private int sessions;
        private int forwards;
        private int batches;
        private int polls;
        private int accepted;
        private bool stopped;
        private Socket server;
        private Thread acceptor;

        public void Start()
        {
            server = new Socket(Host.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
            server.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            server.Bind(new IPEndPoint(Host, Port));
            server.Listen(64);
            Port = ((IPEndPoint)server.LocalEndPoint).Port;
            Url = "http://" + (AddressFamily.InterNetworkV6 == Host.AddressFamily ? "[" + Host + "]" : Host.ToString())
                + ":" + Port;
            acceptor = new Thread(Accept) { IsBackground = true };
            acceptor.Start();
        }

        public void Stop()
        {
            List<Socket> open;
            lock (mu)
            {
                if (stopped)
                {
                    return;
                }
                stopped = true;
                open = new List<Socket>(conns);
            }
            stopping.Set();
            released.Set();
            acceptor.Join(5000);
            Shut(server);
            foreach (Socket conn in open)
            {
                Shut(conn);
            }
        }

        /// <summary>The held forwards end, unanswered.</summary>
        public void Release()
        {
            released.Set();
        }

        public List<Seen> Calls(string path)
        {
            lock (mu)
            {
                return seen.Where(one => path == one.Path).ToList();
            }
        }

        public List<Seen> All()
        {
            lock (mu)
            {
                return new List<Seen>(seen);
            }
        }

        /// <summary>The paths of the http events posted to /v1/events, in the order posted.</summary>
        public List<string> PostedPaths()
        {
            var out_ = new List<string>();
            foreach (Seen call in Calls("/v1/events"))
            {
                foreach (string line in call.Body.Split('\n'))
                {
                    if (0 < line.Length && Json.Parse(line) is Dictionary<string, object> ev
                        && "http".Equals(ev.GetValueOrDefault("kind")))
                    {
                        out_.Add((string)HttpOf(ev)["path"]);
                    }
                }
            }
            return out_;
        }

        public bool WasCut(string path)
        {
            lock (mu)
            {
                return cut.Contains(path);
            }
        }

        public List<string> Cuts()
        {
            lock (mu)
            {
                return new List<string>(cut);
            }
        }

        public int OpenConnections()
        {
            lock (mu)
            {
                return conns.Count;
            }
        }

        public int Accepted()
        {
            lock (mu)
            {
                return accepted;
            }
        }

        private bool Stopped()
        {
            lock (mu)
            {
                return stopped;
            }
        }

        // Polled, so Stop() ends it without depending on how a close wakes Accept().
        private void Accept()
        {
            while (!Stopped())
            {
                Socket conn;
                try
                {
                    if (!server.Poll(50_000, SelectMode.SelectRead))
                    {
                        continue;
                    }
                    conn = server.Accept();
                }
                catch (Exception)
                {
                    return;
                }
                lock (mu)
                {
                    if (stopped)
                    {
                        Shut(conn);
                        return;
                    }
                    conns.Add(conn);
                    accepted++;
                }
                new Thread(() => Serve(conn)) { IsBackground = true }.Start();
            }
        }

        private void Serve(Socket conn)
        {
            try
            {
                using (var stream = new NetworkStream(conn, false))
                {
                    Request req = Request.Read(stream);
                    if (null != req && Handle(conn, stream, req) && !Closes)
                    {
                        Gone(stream);
                    }
                }
            }
            catch (Exception)
            {
            }
            finally
            {
                Shut(conn);
                lock (mu)
                {
                    conns.Remove(conn);
                }
            }
        }

        // Until the client hangs up, or Stop() does it for them.
        private static void Gone(NetworkStream stream)
        {
            try
            {
                var buf = new byte[256];
                while (0 < stream.Read(buf, 0, buf.Length))
                {
                }
            }
            catch (Exception)
            {
            }
        }

        // Whether the answer went whole.
        private bool Handle(Socket conn, NetworkStream stream, Request req)
        {
            var call = new Seen(req.Method, req.Path, req.Query, req.Pairs, Encoding.UTF8.GetString(req.Body));
            int count;
            lock (mu)
            {
                seen.Add(call);
                count = counts[req.Path] = counts.GetValueOrDefault(req.Path) + 1;
            }
            int ms = null == Delay ? 0 : Delay(req.Path, call.Body, count);
            if (0 < ms && stopping.Wait(ms))
            {
                return false;
            }
            if (Silent.Contains(req.Path))
            {
                Gone(stream);
                lock (mu)
                {
                    cut.Add(req.Path);
                }
                return false;
            }

            if ("/v1/health" == req.Path)
            {
                string nonce = QueryValue(req.Query, "nonce");
                var extra = new List<string[]>();
                if ("latin1" == Proof)
                {
                    // What a server writing UTF-8 into a header sends.
                    extra.Add(new[] { "Station-Proof",
                        Encoding.Latin1.GetString(Encoding.UTF8.GetBytes(new string('é', 64))) });
                }
                else if ("wrong" == Proof)
                {
                    extra.Add(new[] { "Station-Proof", HmacHex("not-the-token", nonce) });
                }
                else if ("none" != Proof)
                {
                    extra.Add(new[] { "Station-Proof", HmacHex(AttachToken, nonce) });
                }
                return Answer(conn, stream, req.Path, 200, Map("ok", true, "protocol", 1), extra);
            }
            if ("Bearer " + AttachToken != call.Get("authorization") || "1" != call.Get("station-protocol"))
            {
                return Send(conn, stream, req.Path, 401, JsonPairs(),
                    Encoding.UTF8.GetBytes(WireFailure("station_token_allow", "no")));
            }
            if (req.Path.StartsWith("/v1/policy/", StringComparison.Ordinal))
            {
                return Polled(conn, stream, req);
            }

            switch (req.Path)
            {
                case "/v1/register":
                {
                    int n;
                    lock (mu)
                    {
                        n = ++sessions;
                    }
                    Reply refused = Register?.Invoke(n);
                    if (null != refused)
                    {
                        return Send(conn, stream, req.Path, refused.Status, refused.Pairs, refused.Body);
                    }
                    Dictionary<string, object> bound = null == Binding
                        ? Map("state", "approved", "resolve", "library", "ttlSeconds", 300)
                        : Binding(n);
                    return Answer(conn, stream, req.Path, 200, Map("session", "s" + n, "binding", bound),
                        new List<string[]>());
                }
                case "/v1/events":
                {
                    int b;
                    lock (mu)
                    {
                        b = ++batches;
                    }
                    int status = null == Events ? 200 : Events(b);
                    if (200 != status)
                    {
                        return Send(conn, stream, req.Path, status, JsonPairs(),
                            Encoding.UTF8.GetBytes(WireFailure("station_no_session", "gone")));
                    }
                    int lines = call.Body.Split('\n').Count(line => 0 < line.Length);
                    return Answer(conn, stream, req.Path, 200, Map("accepted", lines), new List<string[]>());
                }
                case "/v1/session":
                    return Answer(conn, stream, req.Path, 200, Map("ok", true, "removed", true),
                        new List<string[]>());
                case "/v1/forward":
                    return Forwarded(conn, stream, req, call);
                default:
                    return Send(conn, stream, req.Path, 404, JsonPairs(),
                        Encoding.UTF8.GetBytes(WireFailure("station_no_route", req.Path)));
            }
        }

        private bool Polled(Socket conn, NetworkStream stream, Request req)
        {
            string instance = Uri.UnescapeDataString(req.Path.Substring("/v1/policy/".Length));
            double version = double.TryParse(QueryValue(req.Query, "version"),
                System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture,
                out double given) ? given : double.NaN;
            int n;
            lock (mu)
            {
                n = ++polls;
            }
            Dictionary<string, object> got = Policy?.Invoke(instance, version, n);
            if (null == got)
            {
                Gone(stream);
                lock (mu)
                {
                    cut.Add(req.Path);
                }
                return false;
            }
            if (true.Equals(got.GetValueOrDefault("cut")))
            {
                Reset(conn);
                return false;
            }
            if (got.ContainsKey("status"))
            {
                return Send(conn, stream, req.Path, Convert.ToInt32(got["status"]), JsonPairs(),
                    Encoding.UTF8.GetBytes(WireFailure("station_no_route", "no")));
            }
            return Answer(conn, stream, req.Path, 200,
                Map("ref", instance, "version", got["version"], "state", "approved"), new List<string[]>());
        }

        private bool Forwarded(Socket conn, NetworkStream stream, Request req, Seen call)
        {
            int n;
            lock (mu)
            {
                n = ++forwards;
            }
            if (Hold.Contains(n))
            {
                released.Wait(30000);
                Shut(conn);
                return false;
            }
            var env = Json.Parse(call.Body) as Dictionary<string, object> ?? new Dictionary<string, object>();
            Reply given = null == Forward
                ? ReplyWith(200, Attach.JsonText(Map("echo", env.GetValueOrDefault("url"))),
                    "Station-Status", "201", "Station-Up-Content-Type", "application/json",
                    "Station-Up-X-Rep", "a", "Station-Up-X-Rep", "b")
                : Forward(env, call, n);
            return Send(conn, stream, req.Path, given.Status, given.Pairs, given.Body);
        }

        private static List<string[]> JsonPairs()
        {
            return new List<string[]> { new[] { "Content-Type", "application/json" } };
        }

        private bool Answer(Socket conn, NetworkStream stream, string path, int status, object value,
            List<string[]> extra)
        {
            List<string[]> pairs = JsonPairs();
            pairs.AddRange(extra);
            return Send(conn, stream, path, status, pairs, Encoding.UTF8.GetBytes(Attach.JsonText(value)));
        }

        private bool Send(Socket conn, NetworkStream stream, string path, int status, List<string[]> pairs,
            byte[] data)
        {
            var head = new StringBuilder();
            head.Append("HTTP/1.1 ").Append(status).Append(' ').Append(Reason(status)).Append("\r\n");
            foreach (string[] pair in pairs)
            {
                head.Append(pair[0]).Append(": ").Append(pair[1]).Append("\r\n");
            }
            head.Append("Content-Length: ").Append(data.Length).Append("\r\n");
            if (Closes)
            {
                head.Append("Connection: close\r\n");
            }
            head.Append("\r\n");
            stream.Write(Encoding.Latin1.GetBytes(head.ToString()));
            if (Stall.Contains(path))
            {
                stream.Write(data, 0, Math.Min(4, data.Length));
                stream.Flush();
                Gone(stream);
            }
            else if (CutShort.Contains(path))
            {
                stream.Write(data, 0, Math.Min(4, data.Length));
                stream.Flush();
            }
            else if (Trickle.Contains(path))
            {
                if (Dribbled(conn, stream, data))
                {
                    return true;
                }
            }
            else
            {
                stream.Write(data);
                stream.Flush();
                return true;
            }
            lock (mu)
            {
                cut.Add(path);
            }
            return false;
        }

        // Whether every byte went before the client hung up; each comes
        // sooner than any socket timeout would end the read.
        private static bool Dribbled(Socket conn, NetworkStream stream, byte[] data)
        {
            try
            {
                foreach (byte one in data)
                {
                    stream.WriteByte(one);
                    stream.Flush();
                    if (conn.Poll(300_000, SelectMode.SelectRead) && 0 == conn.Available)
                    {
                        return false;
                    }
                }
                return true;
            }
            catch (Exception)
            {
                return false;
            }
        }

        private static string Reason(int status)
        {
            switch (status)
            {
                case 200:
                    return "OK";
                case 401:
                    return "Unauthorized";
                case 403:
                    return "Forbidden";
                case 404:
                    return "Not Found";
                case 500:
                    return "Internal Server Error";
                default:
                    return "Status";
            }
        }
    }

    // HttpClient sends a request without a body again when its connection
    // closes cleanly before any answer, but not when it is reset.
    private static void Reset(Socket sock)
    {
        try
        {
            sock.LingerState = new LingerOption(true, 0);
            sock.Close();
        }
        catch (Exception)
        {
        }
    }

    private static void Shut(Socket sock)
    {
        try
        {
            sock?.Close();
        }
        catch (Exception)
        {
        }
    }

    private static string QueryValue(string query, string name)
    {
        if (null == query)
        {
            return "";
        }
        foreach (string part in query.Split('&'))
        {
            int eq = part.IndexOf('=');
            string key = 0 > eq ? part : part.Substring(0, eq);
            if (name == Uri.UnescapeDataString(key.Replace('+', ' ')))
            {
                return 0 > eq ? "" : Uri.UnescapeDataString(part.Substring(eq + 1).Replace('+', ' '));
            }
        }
        return "";
    }

    /// <summary>One request as it came: the head, then a body of its declared length.</summary>
    private sealed class Request
    {
        public readonly string Method;
        public readonly string Path;
        public readonly string Query;
        public readonly List<string[]> Pairs;
        public readonly byte[] Body;

        private Request(string method, string path, string query, List<string[]> pairs, byte[] body)
        {
            Method = method;
            Path = path;
            Query = query;
            Pairs = pairs;
            Body = body;
        }

        public static Request Read(Stream input)
        {
            var head = new MemoryStream();
            int matched = 0;
            while (4 > matched)
            {
                int one = input.ReadByte();
                if (0 > one)
                {
                    return null;
                }
                head.WriteByte((byte)one);
                matched = ('\r' == one && (0 == matched || 2 == matched))
                    || ('\n' == one && (1 == matched || 3 == matched)) ? matched + 1
                    : '\r' == one ? 1 : 0;
            }
            string[] lines = Encoding.Latin1.GetString(head.ToArray()).Split("\r\n");
            string[] first = lines[0].Split(' ');
            string target = 1 < first.Length ? first[1] : "/";
            int mark = target.IndexOf('?');
            var pairs = new List<string[]>();
            long length = 0;
            for (int at = 1; at < lines.Length; at++)
            {
                int colon = lines[at].IndexOf(':');
                if (0 < colon)
                {
                    string name = lines[at].Substring(0, colon).Trim();
                    string value = lines[at].Substring(colon + 1).Trim();
                    pairs.Add(new[] { name, value });
                    if (string.Equals("content-length", name, StringComparison.OrdinalIgnoreCase))
                    {
                        length = long.Parse(value);
                    }
                }
            }
            var body = new byte[length];
            int got = 0;
            while (got < length)
            {
                int n = input.Read(body, got, (int)length - got);
                if (0 == n)
                {
                    return null;
                }
                got += n;
            }
            return new Request(first[0], 0 > mark ? target : target.Substring(0, mark),
                0 > mark ? null : target.Substring(mark + 1), pairs, body);
        }
    }

    // --- the library side ---

    private static Dictionary<string, object> AttachSdkConfig(string slug)
    {
        return Map(
            "main", Map("name", char.ToUpperInvariant(slug[0]) + slug.Substring(1),
                "slug", slug, "version", "0.0.1", "target", "csharp"),
            "feature", Map(),
            "options", Map("base", "http://api.test", "auth", Map("prefix", "Bearer"),
                "entity", Map()),
            "entity", Map());
    }

    /// <summary>What the generated feature keeps on an operation's context.</summary>
    private sealed class Op
    {
        public string Corr;
        public long? Start;
        public bool Raw;
    }

    /// <summary>
    /// One SDK bound to the station as the generated feature binds it,
    /// sending as the SDK's pipeline does: the placeholder in its auth
    /// header, where construction through station planted it (design 3.6).
    /// </summary>
    private sealed class Harness
    {
        public readonly Station St;
        public readonly string Name;
        public readonly Dictionary<string, object> Options;
        public readonly Station.TransportFunc Base;

        public Harness(Station st, string slug, Station.TransportFunc base_,
            Dictionary<string, object> fopts = null)
        {
            St = st;
            Base = base_;
            Options = Map("apikey", SecretBroker.PlaceholderFor(slug));
            Dictionary<string, object> binding = st.FeatureBinding(this, new List<string> { "station" }, null,
                AttachSdkConfig(slug), Options, fopts ?? Map("active", true));
            Name = (string)binding["plugin"];
        }

        public Op NewOp()
        {
            return new Op();
        }

        public void Begin(Op op)
        {
            op.Corr = St.NextCorr();
            op.Start = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        }

        public void Done(Op op, string entity, string opname)
        {
            St.OpEvent(Name, op.Corr, op.Start, entity, opname, "ok");
        }

        public object Fetch(string fullurl, Dictionary<string, object> fetchdef, Op op)
        {
            return St.Transport(Name, fullurl, fetchdef, true, op?.Corr, null != op && op.Raw, Base);
        }

        public object Send(string fullurl, Dictionary<string, object> extra, Op op)
        {
            var headers = Map("authorization", "Bearer " + Options["apikey"]);
            var fetchdef = Map("method", "GET");
            if (null != extra)
            {
                foreach (KeyValuePair<string, object> one in extra)
                {
                    if ("headers" == one.Key)
                    {
                        foreach (KeyValuePair<string, object> header in (Dictionary<string, object>)one.Value)
                        {
                            headers[header.Key] = header.Value;
                        }
                    }
                    else
                    {
                        fetchdef[one.Key] = one.Value;
                    }
                }
            }
            fetchdef["headers"] = headers;
            return Fetch(fullurl, fetchdef, op);
        }

        public Dictionary<string, object> Must(string fullurl, Dictionary<string, object> extra = null,
            Op op = null)
        {
            try
            {
                return (Dictionary<string, object>)Send(fullurl, extra, op);
            }
            catch (Exception err)
            {
                throw new InvalidOperationException("station: check failed: send " + fullurl + ": " + err);
            }
        }

        public StationError Code(string fullurl, Dictionary<string, object> extra = null)
        {
            try
            {
                Send(fullurl, extra, null);
            }
            catch (StationError err)
            {
                return err;
            }
            catch (Exception err)
            {
                throw new InvalidOperationException("station: check failed: send " + fullurl
                    + ": expected a station error, got " + err);
            }
            throw new InvalidOperationException("station: check failed: send " + fullurl
                + ": expected a station error, got none");
        }
    }

    /// <summary>What went around the proxy, as the SDK's own transport saw it.</summary>
    private sealed class Direct
    {
        public readonly string Url;
        public readonly Dictionary<string, object> Def;

        public Direct(string url, Dictionary<string, object> def)
        {
            Url = url;
            Def = def;
        }
    }

    /// <summary>acme bound to the station; what goes around the proxy answers "direct".</summary>
    private static Harness BoundAcme(Station st, List<Direct> direct)
    {
        return BoundNamed(st, "acme", direct);
    }

    private static Harness BoundNamed(Station st, string slug, List<Direct> direct)
    {
        return new Harness(st, slug, (fullurl, fetchdef) =>
        {
            lock (direct)
            {
                direct.Add(new Direct(fullurl, fetchdef));
            }
            return Map("status", 200, "statusText", "OK", "headers", Map(),
                "json", (Func<object>)(() => null), "body", "direct");
        });
    }

    private static string BodyText(Dictionary<string, object> res)
    {
        object body = res.GetValueOrDefault("body");
        if (body is string text)
        {
            return text;
        }
        if (!(body is Stream stream))
        {
            throw new InvalidOperationException("station: check failed: body: "
                + (null == body ? "null" : body.GetType().Name));
        }
        using (stream)
        using (var into = new MemoryStream())
        {
            stream.CopyTo(into);
            return Encoding.UTF8.GetString(into.ToArray());
        }
    }

    private static List<string> Warns(Station st)
    {
        var out_ = new List<string>();
        foreach (Dictionary<string, object> ev in st.Events())
        {
            if ("station".Equals(ev.GetValueOrDefault("kind"))
                && ev.GetValueOrDefault("meta") is IDictionary<string, object> meta
                && meta.TryGetValue("warn", out object warn) && warn is string text)
            {
                out_.Add(text);
            }
        }
        return out_;
    }

    // The link hands a warning over after releasing its lock, so its state can be seen first.
    private static List<string> WarnsOnce(Station st, int count)
    {
        Until("the warning", 3000, () => Warns(st).Count >= count);
        return Warns(st);
    }

    private static int WarnsWith(Station st, string part)
    {
        return Warns(st).Count(warn => warn.Contains(part));
    }

    private static List<Dictionary<string, object>> HttpEvents(Station st)
    {
        return st.Events().Where(ev => "http".Equals(ev.GetValueOrDefault("kind"))).ToList();
    }

    private static Dictionary<string, object> HttpOf(Dictionary<string, object> ev)
    {
        return (Dictionary<string, object>)ev["http"];
    }

    private static Dictionary<string, object> EnvOf(Seen call)
    {
        return (Dictionary<string, object>)Json.Parse(call.Body);
    }

    private static bool EventsHold(Station st, string text)
    {
        return Attach.JsonText(st.Events()).Contains(text);
    }

    private static Dictionary<string, object> CarriesBinding()
    {
        return Map("state", "approved", "resolve", "library", "ttlSeconds", 300,
            "carries", Vals("body", "url"));
    }

    private static Func<int, Dictionary<string, object>> Always(Dictionary<string, object> binding)
    {
        return n => binding;
    }

    private static Dictionary<string, object> ProxyOf(Station st)
    {
        return (Dictionary<string, object>)st.Status()["proxy"];
    }

    private static Func<bool> AttachedOf(Station st)
    {
        return () => "attached".Equals(st.Status()["mode"]);
    }

    private static Func<bool> SoloOf(Station st)
    {
        return () => "solo".Equals(ProxyOf(st)["state"]);
    }

    private static Func<bool> SessionsOf(Station st)
    {
        return () => 0 < ((List<object>)ProxyOf(st)["sessions"]).Count;
    }

    private static List<object> States(Station st)
    {
        return ((List<object>)ProxyOf(st)["sessions"]).Select(row => Descriptor.GetProp(row, "state")).ToList();
    }

    private static Func<bool> Ended(FakeProxy fake, string sid)
    {
        return () => fake.Calls("/v1/session").Any(call =>
            "DELETE" == call.Method && sid == call.Get("station-session"));
    }

    private static List<string> SessionsSeen(List<Seen> calls)
    {
        return calls.Select(call => call.Get("station-session")).ToList();
    }

    private static List<Seen> BatchesWith(FakeProxy fake, string plugin)
    {
        return fake.Calls("/v1/events").Where(call => call.Body.Split('\n').Any(line =>
            0 < line.Length && Json.Parse(line) is Dictionary<string, object> ev
            && "http".Equals(ev.GetValueOrDefault("kind")) && plugin.Equals(ev.GetValueOrDefault("plugin"))))
            .ToList();
    }
}

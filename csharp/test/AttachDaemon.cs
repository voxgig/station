// station-attach.md §8: the library against the real daemon from proxy/,
// built with `make -C proxy build`. It skips, naming why, when absent.
// java/test/com/voxgig/station/AttachDaemonTest.java is the suite this one
// ports.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

using Voxgig.Sekreto;
using Voxgig.Station;

internal static partial class Program
{
    private const string DaemonValue = "sk_live_daemon_7";

    private static readonly HttpClient DaemonClient = new HttpClient(new SocketsHttpHandler
    {
        UseProxy = false,
        AllowAutoRedirect = false,
    })
    {
        Timeout = TimeSpan.FromSeconds(10),
    };

    private static void AttachDaemonCases()
    {
        TestCase("attach daemon: forwards, captures without the credential, and ends the session", () =>
        {
            var d = new Daemon();
            // The API echoes the credential back: design 15's capture case.
            DaemonUp up = d.WithDaemon(Map("acme", Map("capture", "full")), req => new UpAnswer(
                "you sent " + PairOf(req, "authorization"),
                "Content-Type", "text/plain", "X-Rep", "a", "X-Rep", "b"));
            Station st = DaemonStation(up.Base, LibraryConfig(null));
            Harness h = BoundToDaemon(st);

            Op op = h.NewOp();
            h.Begin(op);
            Dictionary<string, object> res = h.Must(up.Api + "/echo", null, op);
            Eq(res["status"], 200, "status");
            Eq(Descriptor.AsMap(res["headers"])["x-rep"], "a, b", "repeated");
            Eq(BodyText(res), "you sent Bearer " + DaemonValue, "the API got the real value");

            var captures = (List<object>)up.Wire.Call("GET", "/v1/traffic?plugin=acme", null)["captures"];
            Eq(captures.Count, 1, "captures");
            var capture = (Dictionary<string, object>)captures[0];
            object corr = HttpEvents(st)[0].GetValueOrDefault("corr");
            Check(corr is string text && 0 < text.Length, "corr");
            Eq(capture["corr"], corr, "the capture's corr");
            Eq(capture["status"], 200, "the capture's status");
            Eq(capture["depth"], "full", "Station-Redact let the daemon keep the bodies");
            HoldsNone("the capture", capture);

            Check(Attach.JsonText(up.Wire.Call("GET", "/v1/status", null)).Contains("acme"),
                "the session is live in the daemon's status");
            st.Close();
            Check(!Attach.JsonText(up.Wire.Call("GET", "/v1/status", null).GetValueOrDefault("sessions"))
                .Contains("acme"), "close ended the session");
        });

        TestCase("attach daemon: places a credential in the query and carries bytes, capturing neither", () =>
        {
            var d = new Daemon();
            var got = new List<byte[]>();
            DaemonUp up = d.WithDaemon(Map("acme", Map("capture", "full")), req =>
            {
                lock (got)
                {
                    got.Add(req.Body);
                }
                return new UpAnswer("you sent " + req.Path + (null == req.Query ? "" : "?" + req.Query),
                    "Content-Type", "text/plain");
            });
            Station st = DaemonStation(up.Base, LibraryConfig(null));
            Harness h = BoundToDaemon(st);

            string target = up.Api + "/up?key=" + Uri.EscapeDataString((string)h.Options["apikey"]);
            byte[] sent = { 0, 0xff, 0xfe, 1 };
            Dictionary<string, object> res = h.Must(target, Map("method", "PUT", "body", sent,
                "headers", Map("content-type", "application/octet-stream")));
            Eq(res["status"], 200, "status");
            Eq(BodyText(res), "you sent /up?key=" + DaemonValue, "the API got the value in its query");
            lock (got)
            {
                Eq(got.Count, 1, "one request");
                Check(sent.SequenceEqual(got[0]), "and the bytes as the SDK sent them");
            }

            var capture = (Dictionary<string, object>)((List<object>)up.Wire.Call("GET",
                "/v1/traffic?plugin=acme", null)["captures"])[0];
            Eq(capture["reqUrl"], target, "the capture keeps the placeholder");
            Eq(capture["reqBinary"], true, "reqBinary");
            Eq(capture["reqBodyBytes"], 4, "reqBodyBytes");
            Eq(capture["replayable"], false, "replayable");
            Check(!capture.ContainsKey("reqBody"), "bytes are recorded by their size alone");
            Eq(capture["resBody"], "you sent /up?key=[redacted]", "resBody");
            HoldsNone("the capture", capture);
        });

        TestCase("attach daemon: fails the read of a body the API cuts short, and stays attached", () =>
        {
            var d = new Daemon();
            DaemonUp up = d.WithDaemon(Map("acme", Map()), req => "/short" == req.Path
                ? new UpAnswer("{\"partial\":\"seven").Declaring(100)
                : "/gzip" == req.Path
                    ? new UpAnswer("this is not gzip", "Content-Encoding", "gzip")
                    : new UpAnswer("whole"));
            Station st = DaemonStation(up.Base, LibraryConfig(null));
            Harness h = BoundToDaemon(st);

            foreach (string path in new[] { "/short", "/gzip" })
            {
                object res = null;
                Exception failed = null;
                try
                {
                    res = h.Send(up.Api + path, null, null);
                }
                catch (Exception err)
                {
                    failed = err;
                }
                Check(null != failed, "the read of " + path + " through the proxy fails too, not "
                    + Attach.JsonText(res));
            }
            Check(AttachedOf(st)(), "a body that failed is not a lost proxy");
            Eq(BodyText(h.Must(up.Api + "/whole")), "whole", "the next call reads whole");
            int failures = ((List<object>)up.Wire.Call("GET", "/v1/traffic?plugin=acme", null)["captures"])
                .Count(one => (((Dictionary<string, object>)one).GetValueOrDefault("reason") as string ?? "")
                    .Contains("upstream body failed"));
            Eq(failures, 2, "the daemon recorded both failures");
        });

        TestCase("attach daemon: renews a grant the testkit clock expires and sends once more", () =>
        {
            var d = new Daemon();
            var exchanges = new List<object>();
            foreach (string name in new[] { "first", "second" })
            {
                exchanges.Add(Map("name", name,
                    "request", Map("method", "GET", "url", "https://api.acme.test/item",
                        "headers", Map("authorization", "Bearer " + DaemonValue)),
                    "response", Map("headers", Map("content-type", "text/plain"), "body", name)));
            }
            Wire wire = d.WithTestkit(Map("station", 1, "profiles", Map("default", Map(
                    "secrets", Map("providers", Vals(
                        Map("kind", "memory", "values", Map("ACME_APIKEY", DaemonValue)))),
                    "sdk", Map("acme", Map("resolve", "proxy", "capture", "full",
                        "policy", Map("hosts", Vals("api.acme.test"))))))),
                Map("transcript", 1, "exchanges", exchanges));

            wire.Call("POST", "/v1/approve/acme", null);
            Station st = DaemonStation(wire.Url, Map("station", 1, "profiles", Map("default",
                Map("sdk", Map("acme", Map("resolve", "proxy"))))));
            Harness h = BoundToDaemon(st);
            Check(!Convert.ToString(h.Options["apikey"]).Contains(DaemonValue),
                "the application never holds the value");

            Eq(BodyText(h.Must("https://api.acme.test/item")), "first", "first");
            List<object> before = SessionIds(wire);

            Eq(wire.Call("POST", "/v1/testkit/clock", Map("advance", "16m"))["clock"],
                "2026-01-01T00:16:00Z", "clock");
            Eq(BodyText(h.Must("https://api.acme.test/item")), "second",
                "the daemon refused the expired grant, and the library renewed it and sent once more");

            Check(SessionIds(wire).Any(one => !before.Contains(one)), "renewal registered a new session");
            Dictionary<string, object> kit = wire.Call("GET", "/v1/testkit", null);
            Eq(((List<object>)kit["exchanges"]).Select(one => Descriptor.AsMap(one)["used"]).ToList(),
                Vals(true, true), "every exchange used");
            Eq(kit["unmatched"], 0, "every request the daemon sent was one the transcript expected");
            Dictionary<string, object> traffic = wire.Call("GET", "/v1/traffic?plugin=acme", null);
            Eq(((List<object>)traffic["captures"]).Count, 2, "captures");
            HoldsNone("the traffic", traffic);
        });

        TestCase("attach daemon: an approval and a revocation reach a running station through its policy poll", () =>
        {
            var d = new Daemon();
            Wire wire = d.WithTestkit(Map("station", 1, "profiles", Map("default", Map(
                    "secrets", Map("providers", Vals(
                        Map("kind", "memory", "values", Map("ACME_APIKEY", DaemonValue)))),
                    "sdk", Map("acme", Map("resolve", "proxy", "capture", "full",
                        "policy", Map("hosts", Vals("api.acme.test"))))))),
                Map("transcript", 1, "exchanges", Vals(Map("name", "item",
                    "request", Map("method", "GET", "url", "https://api.acme.test/item",
                        "headers", Map("authorization", "Bearer " + DaemonValue)),
                    "response", Map("headers", Map("content-type", "text/plain"), "body", "item")))));
            Station st = DaemonStation(wire.Url, Map("station", 1, "profiles", Map("default",
                Map("sdk", Map("acme", Map("resolve", "proxy"))))));
            Harness h = BoundToDaemon(st);
            Func<string> state = () => string.Join(",", States(st));
            Until("pending", 5000, () => "pending" == state());
            List<object> pending = SessionIds(wire);

            wire.Call("POST", "/v1/approve/acme", null);
            Until("approved", 5000, () => "approved" == state());
            Until("the session the pending policy bound is ended", 5000, () => 1 == SessionIds(wire).Count);
            List<object> approved = SessionIds(wire);
            Check(!pending.Contains(approved[0]), "the approval registered the instance again, before any call");

            Eq(BodyText(h.Must("https://api.acme.test/item")), "item", "item");
            Eq(SessionIds(wire), approved, "the call went with the grant that registration brought");

            wire.Call("DELETE", "/v1/grants/acme", null);
            Until("registered again", 5000, () =>
            {
                List<object> now = SessionIds(wire);
                return 1 == now.Count && !approved.Contains(now[0]);
            });
            Eq(state(), "approved", "a revocation ends the grant, and the instance registers again under its approval");
        });
    }

    private static string DaemonBin()
    {
        string given = Environment.GetEnvironmentVariable("STATION_PROXY_BIN");
        if (!string.IsNullOrEmpty(given))
        {
            return given;
        }
        for (var dir = new DirectoryInfo(Directory.GetCurrentDirectory()); null != dir; dir = dir.Parent)
        {
            if (Directory.Exists(Path.Combine(dir.FullName, "proxy")) && Directory.Exists(Path.Combine(dir.FullName, "spec")))
            {
                return Path.Combine(dir.FullName, "proxy", "voxgig-station");
            }
        }
        return Path.GetFullPath(Path.Combine("..", "proxy", "voxgig-station"));
    }

    /// <summary>The daemon's own API, as a tool that holds its token calls it.</summary>
    private sealed class Wire
    {
        public readonly string Url;
        private readonly string token;

        public Wire(string url, string token)
        {
            Url = url;
            this.token = token;
        }

        public Dictionary<string, object> Call(string method, string path, object body)
        {
            using (var req = new HttpRequestMessage(new HttpMethod(method), Url + path))
            {
                req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + token);
                req.Headers.TryAddWithoutValidation("Station-Protocol", "1");
                if (null != body)
                {
                    req.Content = new StringContent(Attach.JsonText(body), Encoding.UTF8, "application/json");
                }
                using (HttpResponseMessage res = DaemonClient.Send(req))
                {
                    string text = res.Content.ReadAsStringAsync().GetAwaiter().GetResult();
                    return (Dictionary<string, object>)Json.Parse(text);
                }
            }
        }
    }

    /// <summary>
    /// What the API answers: text, then header names and values in turn, and a length to declare
    /// in place of the text's, which sends the text and closes short of it.
    /// </summary>
    private sealed class UpAnswer
    {
        public readonly List<string[]> Pairs = new List<string[]>();
        public readonly string Text;
        public long? Declared;

        public UpAnswer(string text, params string[] namevalue)
        {
            Text = text;
            for (int at = 0; at + 1 < namevalue.Length; at += 2)
            {
                Pairs.Add(new[] { namevalue[at], namevalue[at + 1] });
            }
        }

        public UpAnswer Declaring(long length)
        {
            Declared = length;
            return this;
        }
    }

    /// <summary>An API on loopback answering each request with 200 and what `answer` gives.</summary>
    private sealed class Upstream
    {
        public readonly int Port;
        private readonly Func<Request, UpAnswer> answer;
        private readonly Socket server;
        private readonly Thread acceptor;
        private volatile bool stopped;

        public Upstream(Func<Request, UpAnswer> answer)
        {
            this.answer = answer;
            server = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
            server.Bind(new IPEndPoint(IPAddress.Loopback, 0));
            server.Listen(16);
            Port = ((IPEndPoint)server.LocalEndPoint).Port;
            acceptor = new Thread(Accept) { IsBackground = true };
            acceptor.Start();
        }

        public void Stop()
        {
            stopped = true;
            acceptor.Join(5000);
            Shut(server);
        }

        private void Accept()
        {
            while (!stopped)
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
                    if (null == req)
                    {
                        return;
                    }
                    UpAnswer said = answer(req);
                    byte[] data = Encoding.UTF8.GetBytes(said.Text);
                    var head = new StringBuilder("HTTP/1.1 200 OK\r\n");
                    foreach (string[] pair in said.Pairs)
                    {
                        head.Append(pair[0]).Append(": ").Append(pair[1]).Append("\r\n");
                    }
                    head.Append("Content-Length: ").Append(said.Declared ?? data.Length)
                        .Append("\r\nConnection: close\r\n\r\n");
                    stream.Write(Encoding.Latin1.GetBytes(head.ToString()));
                    stream.Write(data);
                    stream.Flush();
                }
            }
            catch (Exception)
            {
            }
            finally
            {
                Shut(conn);
            }
        }
    }

    private static string PairOf(Request req, string name)
    {
        return req.Pairs.Where(pair => string.Equals(pair[0], name, StringComparison.OrdinalIgnoreCase))
            .Select(pair => pair[1]).FirstOrDefault();
    }

    private sealed class DaemonUp
    {
        public string Base;
        public string Api;
        public Wire Wire;
    }

    private sealed class Daemon
    {
        private readonly string bin = DaemonBin();

        public Daemon()
        {
            if (!File.Exists(bin))
            {
                throw new SkipCase("no daemon at " + bin + " (make -C proxy build)");
            }
        }

        /// <summary>A daemon whose config declares `sdk`, in front of an API that answers with `answer`.</summary>
        public DaemonUp WithDaemon(Dictionary<string, object> sdk, Func<Request, UpAnswer> answer)
        {
            string home = Home();
            string config = Path.Combine(home, "station.json");
            WriteJson(config, Map("station", 1, "profiles", Map("default", Map("sdk", sdk))));

            var api = new Upstream(answer);
            Cleanup(api.Stop);

            int port;
            using (var free = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp))
            {
                free.Bind(new IPEndPoint(IPAddress.Loopback, 0));
                port = ((IPEndPoint)free.LocalEndPoint).Port;
            }
            string addr = "127.0.0.1:" + port;
            Spawn(new List<string> { "run", "--listen", addr, "--config", config }, home, false);

            string base_ = "http://" + addr;
            string tokenFile = Path.Combine(home, ".voxgig", "station", "token");
            Until("the daemon", 10000, () =>
            {
                if (!File.Exists(tokenFile))
                {
                    return false;
                }
                try
                {
                    using (var cts = new CancellationTokenSource(1000))
                    using (HttpResponseMessage res = DaemonClient.GetAsync(base_ + "/v1/health", cts.Token)
                        .GetAwaiter().GetResult())
                    {
                        return HttpStatusCode.OK == res.StatusCode;
                    }
                }
                catch (Exception)
                {
                    return false;
                }
            });
            var wire = new Wire(base_, File.ReadAllText(tokenFile, Encoding.UTF8).Trim());
            Environment.SetEnvironmentVariable("HOME", home);
            return new DaemonUp { Base = base_, Api = "http://127.0.0.1:" + api.Port, Wire = wire };
        }

        /// <summary>
        /// The daemon in testkit mode: its clock moves only when told, and the
        /// transcript answers for the API, so nothing reaches a network.
        /// </summary>
        public Wire WithTestkit(Dictionary<string, object> config, Dictionary<string, object> transcript)
        {
            string home = Home();
            string configFile = Path.Combine(home, "station.json");
            string transcriptFile = Path.Combine(home, "transcript.json");
            WriteJson(configFile, config);
            WriteJson(transcriptFile, transcript);
            Process proc = Spawn(new List<string> { "testkit", "--config", configFile,
                "--transcript", transcriptFile, "--session-ttl", "1h" }, home, true);

            Task<string> first = proc.StandardOutput.ReadLineAsync();
            Check(first.Wait(10000) && !string.IsNullOrEmpty(first.Result), "testkit printed nothing in 10s");
            // Kept drained, so the daemon never blocks on a full pipe.
            Task.Run(() =>
            {
                try
                {
                    while (null != proc.StandardOutput.ReadLine())
                    {
                    }
                }
                catch (Exception)
                {
                }
            });
            var announced = (Dictionary<string, object>)Json.Parse(first.Result);

            Environment.SetEnvironmentVariable("HOME", home);
            return new Wire((string)announced["url"],
                File.ReadAllText((string)announced["tokenFile"], Encoding.UTF8).Trim());
        }

        private static string Home()
        {
            string home = TempFolder("station-daemon-");
            Cleanup(() => Remove(home));
            return home;
        }

        private Process Spawn(List<string> args, string home, bool output)
        {
            var run = new ProcessStartInfo(bin)
            {
                UseShellExecute = false,
                RedirectStandardInput = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
            };
            foreach (string arg in args)
            {
                run.ArgumentList.Add(arg);
            }
            run.Environment["HOME"] = home;
            Process proc = Process.Start(run);
            Cleanup(() =>
            {
                try
                {
                    proc.Kill(true);
                }
                catch (Exception)
                {
                }
                proc.WaitForExit(10000);
                proc.Dispose();
            });
            proc.StandardInput.Close();
            proc.ErrorDataReceived += (sender, line) => { };
            proc.BeginErrorReadLine();
            if (!output)
            {
                proc.OutputDataReceived += (sender, line) => { };
                proc.BeginOutputReadLine();
            }
            return proc;
        }

        private static void WriteJson(string file, object value)
        {
            File.WriteAllBytes(file, Encoding.UTF8.GetBytes(Attach.JsonText(value)));
        }
    }

    // The library's value comes from its config, not from ACME_APIKEY in the environment.
    private static Dictionary<string, object> LibraryConfig(Dictionary<string, object> sdk)
    {
        var profile = Map("secrets", Map("providers", Vals(
            Map("kind", "memory", "values", Map("ACME_APIKEY", DaemonValue)))));
        if (null != sdk)
        {
            profile["sdk"] = sdk;
        }
        return Map("station", 1, "profiles", Map("default", profile));
    }

    private static Station DaemonStation(string proxy, Dictionary<string, object> config)
    {
        var st = new Station(Map("proxy", proxy, "config", config));
        Cleanup(st.Close);
        Until("attached", 5000, AttachedOf(st));
        return st;
    }

    private static Harness BoundToDaemon(Station st)
    {
        return new Harness(st, "acme", (fullurl, fetchdef) =>
            throw new InvalidOperationException("station: check failed: nothing may go direct: " + fullurl));
    }

    private static void HoldsNone(string what, object value)
    {
        Check(!Attach.JsonText(value).Contains(DaemonValue), what + " holds the value");
    }

    private static List<object> SessionIds(Wire wire)
    {
        var out_ = new List<object>();
        if (wire.Call("GET", "/v1/status", null).GetValueOrDefault("sessions") is List<object> sessions)
        {
            foreach (object one in sessions)
            {
                out_.Add(Descriptor.AsMap(one).GetValueOrDefault("session"));
            }
        }
        return out_;
    }
}

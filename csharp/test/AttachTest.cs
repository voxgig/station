// station-attach.md §8: the library against a fake proxy that speaks the
// wire. java/test/com/voxgig/station/AttachTest.java is the suite this one
// ports, with the cases dart's adds where the C# runtime decides the same
// question. A case that needs VOXGIG_STATION_URL sets it in process, and
// every case ends with the suite's own home and no URL set.

using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using System.Threading;

using Voxgig.Sekreto;
using Voxgig.Station;

internal static partial class Program
{
    private static void AttachCases()
    {
        TestCase("attach: carries the operation as an envelope", () =>
        {
            string home = WithToken(AttachToken);
            string app = Path.Combine(home, "app");
            Directory.CreateDirectory(app);
            File.WriteAllText(Path.Combine(app, "App.csproj"),
                "<Project><PropertyGroup><AssemblyName>attach-app</AssemblyName></PropertyGroup></Project>");
            FakeProxy fake = Fake(null);
            Station st = AttachStation(fake.Url, app, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);

            Op op = h.NewOp();
            h.Begin(op);
            Dictionary<string, object> res = h.Must("http://api.test/notes?q=1", null, op);
            Eq(res["status"], 201, "status");
            Eq(res["statusText"], "Created", "statusText");
            Dictionary<string, object> headers = Descriptor.AsMap(res["headers"]);
            Eq(headers["x-rep"], "a, b", "x-rep");
            Eq(headers["content-type"], "application/json", "content-type");
            Eq(BodyText(res), "{\"echo\":\"http://api.test/notes?q=1\"}", "body");
            Eq(((Func<object>)res["json"])(), Map("echo", "http://api.test/notes?q=1"), "json");
            Eq(res["unreadable"], false, "JSON");
            Eq(direct.Count, 0, "nothing goes direct");
            h.Done(op, "note", "list");

            var reg = (Dictionary<string, object>)Json.Parse(fake.Calls("/v1/register")[0].Body);
            Eq(reg["instance"], "acme", "instance");
            Eq(((Dictionary<string, object>)reg["process"])["lang"], "csharp", "lang");
            Eq(((Dictionary<string, object>)reg["process"])["app"], "attach-app", "app");
            Eq(((Dictionary<string, object>)reg["descriptor"])["slug"], "acme", "slug");

            Seen fwd = fake.Calls("/v1/forward")[0];
            List<Dictionary<string, object>> https = HttpEvents(st);
            Eq(https.Count, 1, "one http event");
            Eq(HttpOf(https[0])["status"], 201, "the event's status");
            Eq(fwd.Get("station-session"), "s1", "session");
            Eq(fwd.Get("station-plugin"), "acme", "plugin");
            Check(null != https[0].GetValueOrDefault("corr"), "the event has a corr");
            Eq(fwd.Get("station-corr"), https[0]["corr"], "corr");
            Eq(fwd.Get("station-redact"), "authorization", "redact");
            Eq(fwd.Values("station-grant"), Vals(), "no grant");
            Eq(EnvOf(fwd), Map("url", "http://api.test/notes?q=1", "method", "GET",
                "headers", Map("authorization", "Bearer " + AttachValue), "body", ""), "envelope");
            foreach (Seen call in fake.All())
            {
                Eq(call.Values("user-agent"), Vals(), "the wire carries no agent of its own: " + call.Path);
            }
            Check(!EventsHold(st, AttachValue), "no event carries the value");

            st.Close();
            List<Seen> ended = fake.Calls("/v1/session");
            Eq(ended.Count, 1, "one session ended");
            Eq(ended[0].Method, "DELETE", "DELETE");
            Eq(ended[0].Get("station-session"), "s1", "the session ended");
            Check(0 < BatchesWith(fake, "acme").Count, "the events reached the proxy");
            foreach (Seen call in fake.All())
            {
                if ("/v1/forward" != call.Path)
                {
                    Check(!call.Body.Contains(AttachValue), "only the envelope carries the value, "
                        + "and Station-Redact names it: " + call.Path);
                }
                Check(!call.Path.StartsWith("/v1/policy/", StringComparison.Ordinal),
                    "a binding without a version starts no poll");
            }
        });

        TestCase("attach: events reach the proxy in a batch while the station is open", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(null);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            Harness h = BoundAcme(st, new List<Direct>());
            Eq(h.Must("http://api.test/x")["status"], 201, "status");
            Until("the batch", 3000, () => 0 < BatchesWith(fake, "acme").Count);
            Eq(BatchesWith(fake, "acme")[0].Get("station-session"), "s1", "the batch's session");
            Check(AttachedOf(st)(), "still attached");
        });

        TestCase("attach: an instance's events wait for its own session", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Register = n =>
            {
                if (2 == n)
                {
                    Pause(1500);
                }
                return null;
            });
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            Harness one = BoundAcme(st, new List<Direct>());
            Until("a session", 3000, SessionsOf(st));
            var two = new Harness(st, "acme", one.Base, Map("active", true, "as", "two"));
            Eq(two.Name, "acme$two", "the second instance");
            Op op = two.NewOp();
            two.Begin(op);
            two.Done(op, "note", "load");
            Eq(one.Must("http://api.test/x")["status"], 201, "status");
            Func<string, List<Seen>> with = plugin => fake.Calls("/v1/events").Where(call =>
                call.Body.Split('\n').Any(line => 0 < line.Length
                    && Json.Parse(line) is Dictionary<string, object> ev
                    && plugin.Equals(ev.GetValueOrDefault("plugin")))).ToList();
            Until("acme's batch", 3000, () => 0 < with("acme").Count);
            Eq(with("acme$two").Count, 0, "the second instance's event waits while it registers");
            Until("the second instance's batch", 5000, () => 0 < with("acme$two").Count);
            Check(SessionsSeen(with("acme$two")).All(id => "s2" == id),
                "under its own session: " + Shown(SessionsSeen(with("acme$two"))));
            Check(SessionsSeen(with("acme")).All(id => "s1" == id),
                "the first's under its own: " + Shown(SessionsSeen(with("acme"))));
        });

        TestCase("attach: without a token is solo at once", () =>
        {
            WithToken("");
            Station st = AttachStation(null, null, null, null);
            Eq(Warns(st), Vals("proxy absent (not found); running solo"), "warns");
            Eq(st.Status()["mode"], "solo", "mode");
            Eq(ProxyOf(st)["state"], "solo", "state");
        });

        foreach (string proof in new[] { "wrong", "none", "latin1" })
        {
            TestCase("attach: a proxy whose proof is " + proof + " reads as absence", () =>
            {
                WithToken(AttachToken);
                FakeProxy fake = Fake(f => f.Proof = proof);
                Station st = AttachStation(fake.Url, null, null, null);
                Until("solo", 3000, SoloOf(st));
                Eq(WarnsOnce(st, 1), Vals("proxy absent (proof-of-token failed); running solo"), "warns");
                var direct = new List<Direct>();
                Harness h = BoundAcme(st, direct);
                Eq(BodyText(h.Must("http://api.test/x")), "direct", "direct");
                Eq(direct.Count, 1, "one direct");
                Eq(Descriptor.AsMap(direct[0].Def["headers"])["authorization"], "Bearer " + AttachValue,
                    "the value goes direct");
                foreach (Seen call in fake.All())
                {
                    Eq(call.Path, "/v1/health", "nothing but the probe reaches it");
                }
            });
        }

        TestCase("attach: require fails each operation naming the cause", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(null);
            fake.Stop();
            Environment.SetEnvironmentVariable("VOXGIG_STATION_URL", fake.Url);
            Station st = AttachStation("require", null, null, null);
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            StationError err = h.Code("http://api.test/x");
            Eq(err.Code, "station_no_proxy", "code");
            Check(err.Message.Contains("(not found)"), err.Message);
            Eq(direct.Count, 0, "no request leaves the process unproxied");
        });

        TestCase("attach: require waits for the probe then sends through the proxy", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(null);
            Environment.SetEnvironmentVariable("VOXGIG_STATION_URL", fake.Url);
            Station st = AttachStation("require", null, null, null);
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            Eq(h.Must("http://api.test/x")["status"], 201, "status");
            Eq(direct.Count, 0, "none direct");
            Eq(fake.Calls("/v1/forward").Count, 1, "one forward");
        });

        TestCase("attach: require reads the token file again before each reprobe", () =>
        {
            string home = WithToken("");
            FakeProxy fake = Fake(null);
            Environment.SetEnvironmentVariable("VOXGIG_STATION_URL", fake.Url);
            Station st = AttachStation("require", null, null, null);
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            Eq(h.Code("http://api.test/x").Code, "station_no_proxy", "code");
            WriteToken(home, AttachToken);
            Pause(1100);
            Eq(h.Must("http://api.test/x")["status"], 201, "status");
            Eq(direct.Count, 0, "none direct");
            Eq(fake.Calls("/v1/forward").Count, 1, "one forward");
        });

        TestCase("attach: under require, a proxy lost during the operation fails it", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Forward = (env, call, n) => ReplyWith(200, "no relay"));
            Environment.SetEnvironmentVariable("VOXGIG_STATION_URL", fake.Url);
            Station st = AttachStation("require", null, null, null);
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            StationError err = h.Code("http://api.test/x");
            Eq(err.Code, "station_no_proxy", "code");
            Eq(err.Message, "station_no_proxy: the proxy was lost during the operation "
                + "(proxy answered 200 without an upstream status)", "message");
            Eq(direct.Count, 0, "nothing direct");
            Eq(ProxyOf(st)["state"], "solo", "detached");
        });

        TestCase("attach: r2 never resolves in process", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = Always(Map("state", "approved",
                "resolve", "proxy", "ttlSeconds", 300, "grant", "g1", "grantTtlSeconds", 900)));
            Station st = AttachStation(fake.Url, null, null, ViaProxy());
            Harness h = BoundAcme(st, new List<Direct>());
            Eq(h.Must("http://api.test/x")["status"], 201, "status");
            Seen fwd = fake.Calls("/v1/forward")[0];
            Eq(fwd.Get("station-grant"), "g1", "grant");
            Eq(fwd.Values("station-redact"), Vals(), "no redact");
            Eq(Descriptor.AsMap(EnvOf(fwd)["headers"])["authorization"], "Bearer [station:acme]",
                "the placeholder travels");
            Eq(st.Plugins()[0]["rung"], "R2", "rung");
        });

        TestCase("attach: r2 without a proxy fails closed", () =>
        {
            WithToken("");
            Station st = AttachStation(null, null, null, ViaProxy());
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            StationError err = h.Code("http://api.test/x");
            Eq(err.Code, "station_no_proxy", "code");
            Check(err.Message.Contains("resolve: proxy"), err.Message);
            Eq(direct.Count, 0, "never falls back to the chain");
        });

        TestCase("attach: r2 pending approval fails closed naming the approval", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = Always(Map("state", "pending",
                "resolve", "library", "ttlSeconds", 300)));
            Station st = AttachStation(fake.Url, null, null, ViaProxy());
            Harness h = BoundAcme(st, new List<Direct>());
            StationError err = h.Code("http://api.test/x");
            Eq(err.Code, "station_no_proxy", "code");
            Check(err.Message.Contains("voxgig-station approve acme"), err.Message);
            Eq(fake.Calls("/v1/forward").Count, 0, "nothing is forwarded");
        });

        TestCase("attach: the proxy's refusals map onto the catalog", () =>
        {
            WithToken(AttachToken);
            var answers = new Dictionary<string, Reply>
            {
                ["host"] = ReplyWith(403, WireFailure("station_host_allow", "egress denied")),
                ["invalid"] = ReplyWith(400, WireFailure("station_forward_invalid", "bad envelope")),
                ["upstream"] = ReplyWith(502, WireFailure("station_upstream", "upstream request failed: refused")),
            };
            string next = "host";
            FakeProxy fake = Fake(f => f.Forward = (env, call, n) => answers[next]);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            Harness h = BoundAcme(st, new List<Direct>());

            StationError host = h.Code("http://api.test/x");
            Eq(host.Code, "station_host_allow", "host code");
            Eq(host.Message, "station_host_allow: egress denied", "host message");

            next = "invalid";
            Eq(h.Code("http://api.test/x").Code, "station_protocol", "invalid code");

            next = "upstream";
            Exception upstream = null;
            try
            {
                h.Send("http://api.test/x", null, null);
            }
            catch (Exception err)
            {
                upstream = err;
            }
            Check(null != upstream, "an upstream failure raises");
            Check(!(upstream is StationError), "an upstream failure is no station error: " + upstream);
            Check(upstream.Message.Contains("upstream request failed"), upstream.Message);
            Eq(st.Status()["mode"], "attached", "a refusal is not a lost proxy");
        });

        TestCase("attach: an escaped surrogate with no partner in an answer reads as U+FFFD", () =>
        {
            WithToken(AttachToken);
            string message = null;
            FakeProxy fake = Fake(f => f.Forward = (env, call, n) => ReplyWith(403,
                "{\"error\":{\"code\":\"station_host_allow\",\"message\":\"" + message + "\"}}"));
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            Harness h = BoundAcme(st, new List<Direct>());
            foreach (var (escaped, text) in new[]
            {
                (@"\ud83d", "\ufffd"), (@"\uDE00x\ud83d\ud83d", "\ufffdx\ufffd\ufffd"),
                (@"\ud83d\ude00", "\ud83d\ude00"), (@"\\ud83d", @"\ud83d"),
            })
            {
                message = escaped;
                Eq(h.Code("http://api.test/x").Message, "station_host_allow: " + text, escaped);
            }
        });

        TestCase("attach: an expired grant re-registers once", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f =>
            {
                f.Binding = Always(Map("state", "approved", "resolve", "proxy", "ttlSeconds", 300,
                    "grant", "g", "grantTtlSeconds", 900, "version", 1));
                f.Forward = (env, call, n) => 1 == n
                    ? ReplyWith(403, WireFailure("station_grant_expired", "expired"))
                    : ReplyWith(200, "ok", "Station-Status", "200");
            });
            Station st = AttachStation(fake.Url, null, null, ViaProxy());
            Harness h = BoundAcme(st, new List<Direct>());
            Until("a poll", 3000, () => 1 == fake.Calls("/v1/policy/acme").Count);
            Dictionary<string, object> res = h.Must("http://api.test/x");
            Eq(BodyText(res), "ok", "body");
            Eq(res["unreadable"], true, "not JSON");
            Eq(SessionsSeen(fake.Calls("/v1/forward")), Vals("s1", "s2"), "sessions");
            Until("the old session is ended", 3000, Ended(fake, "s1"));
            Until("and its poll, while the new one holds", 3000,
                () => 2 == fake.Calls("/v1/policy/acme").Count && 1 == fake.Cuts().Count);
            Eq(fake.Cuts(), Vals("/v1/policy/acme"), "the old session's poll is cut");
        });

        TestCase("attach: a grant two thirds through its life is renewed before the next forward", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = n => Map("state", "approved", "resolve", "proxy",
                "ttlSeconds", 300, "grant", "g" + n, "grantTtlSeconds", 1.5));
            Station st = AttachStation(fake.Url, null, null, ViaProxy());
            Harness h = BoundAcme(st, new List<Direct>());
            h.Must("http://api.test/x");
            Pause(1100);
            h.Must("http://api.test/y");
            List<Seen> forwards = fake.Calls("/v1/forward");
            Eq(SessionsSeen(forwards), Vals("s1", "s2"), "the second forward goes under a new session");
            Eq(forwards.Select(call => call.Get("station-grant")).ToList(), Vals("g1", "g2"),
                "and a renewed grant");
            Eq(fake.Calls("/v1/register").Count, 2, "by registering again");
        });

        TestCase("attach: a lost proxy degrades r1 to direct", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Closes = true);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            Until("a session", 3000, SessionsOf(st));
            fake.Stop();

            Eq(BodyText(h.Must("http://api.test/x")), "direct", "direct");
            Eq(direct.Count, 1, "one direct");
            Eq(st.Status()["mode"], "solo", "mode");
            Check(Warns(st).Any(warn => warn.StartsWith("proxy absent (lost: ECONNREFUSED)",
                StringComparison.Ordinal)), Shown(Warns(st)));
        });

        TestCase("attach: a proxy answer with no upstream status is a lost proxy", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Forward = (env, call, n) => ReplyWith(200, "no relay"));
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            Until("a session", 3000, SessionsOf(st));
            Exception thrown = null;
            try
            {
                h.Send("http://api.test/x", null, null);
            }
            catch (Exception err)
            {
                thrown = err;
            }
            Check(null != thrown && !(thrown is StationError), "a transport error: " + thrown);
            Eq(thrown.Message, "proxy lost during the operation: proxy answered 200 without an "
                + "upstream status", "its message");
            Eq(direct.Count, 0, "delivered, so never sent again");
            Eq(WarnsOnce(st, 1), Vals("proxy absent (lost: proxy answered 200 without an upstream "
                + "status); running solo"), "detached");
        });

        TestCase("attach: an answer cut short fails as a direct read would", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.CutShort.Add("/v1/forward"));
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            Until("a session", 3000, SessionsOf(st));
            Exception thrown = null;
            try
            {
                h.Send("http://api.test/x", null, null);
            }
            catch (Exception err)
            {
                thrown = err;
            }
            Check(null != thrown && !(thrown is StationError), "a read error: " + thrown);
            Check(thrown.Message.StartsWith("fetch: ", StringComparison.Ordinal)
                && null != thrown.InnerException, "as the SDK's fetcher raises one: " + thrown);
            Eq(thrown.Message, "fetch: answer cut short", "its message");
            Eq(st.Status()["mode"], "attached", "the upstream answered");
            Eq(direct.Count, 0, "nothing direct");
        });

        TestCase("attach: a credential in the url goes directly with one warning", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(null);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            string fullurl = "http://api.test/x?key=" + Qp((string)h.Options["apikey"]);
            h.Must(fullurl);
            h.Must(fullurl);
            Eq(direct.Count, 2, "both direct");
            Eq(fake.Calls("/v1/forward").Count, 0, "the proxy never sees it");
            Eq(WarnsWith(st, "goes in the URL"), 1, Shown(Warns(st)));
        });

        TestCase("attach: an r2 placeholder in the url fails closed", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = Always(Map("state", "approved",
                "resolve", "proxy", "ttlSeconds", 300, "grant", "g1", "grantTtlSeconds", 900)));
            Station st = AttachStation(fake.Url, null, null, ViaProxy());
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            StationError err = h.Code("http://api.test/x?key=" + Qp((string)h.Options["apikey"]));
            Eq(err.Code, "station_no_proxy", "code");
            Check(err.Message.Contains("goes in the URL"), err.Message);
            Eq(direct.Count, 0, "none direct");
            Eq(fake.Calls("/v1/forward").Count, 0, "nothing is sent");
        });

        TestCase("attach: a credential in the url rides as station-credential", () =>
        {
            WithToken(AttachToken);
            string value = "sk live/1&é";
            FakeProxy fake = Fake(f => f.Binding = Always(CarriesBinding()));
            Station st = AttachStation(fake.Url, null, value, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            string fullurl = "http://api.test/x?key=" + Qp((string)h.Options["apikey"]) + "&q=1";
            Eq(h.Must(fullurl)["status"], 201, "status");
            Eq(direct.Count, 0, "none direct");
            Seen fwd = fake.Calls("/v1/forward")[0];
            Eq(fwd.Get("station-credential"), "sk%20live%2F1%26%C3%A9", "credential");
            Eq(fwd.Get("station-redact"), "authorization", "redact");
            Dictionary<string, object> env = EnvOf(fwd);
            Eq(env["url"], fullurl, "the url keeps the placeholder");
            Eq(Descriptor.AsMap(env["headers"])["authorization"], "Bearer " + value,
                "the header carries the value");
            Eq(WarnsWith(st, "goes in the URL"), 0, "no warning");
            Check(!EventsHold(st, "sk%20live"), "no event carries the value");
        });

        TestCase("attach: an r2 placeholder in the url goes to a proxy that carries url", () =>
        {
            WithToken(AttachToken);
            Dictionary<string, object> binding = CarriesBinding();
            binding["resolve"] = "proxy";
            binding["grant"] = "g1";
            binding["grantTtlSeconds"] = 900;
            FakeProxy fake = Fake(f => f.Binding = Always(binding));
            Station st = AttachStation(fake.Url, null, null, ViaProxy());
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            string fullurl = "http://api.test/x?key=" + Qp((string)h.Options["apikey"]);
            Eq(h.Must(fullurl)["status"], 201, "status");
            Eq(direct.Count, 0, "none direct");
            Seen fwd = fake.Calls("/v1/forward")[0];
            Eq(fwd.Get("station-grant"), "g1", "grant");
            Eq(fwd.Values("station-credential"), Vals(), "the library holds no value to send");
            Eq(EnvOf(fwd)["url"], fullurl, "url");
        });

        TestCase("attach: bytes go as base64 to a proxy that carries body", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = Always(CarriesBinding()));
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);

            int before = fake.Calls("/v1/forward").Count;
            Eq(h.Must("http://api.test/up", Map("method", "PUT",
                "body", new byte[] { 0, 1, 0xfe, 0xff },
                "headers", Map("content-type", "application/octet-stream")))["status"], 201, "status");
            Dictionary<string, object> raw = EnvOf(fake.Calls("/v1/forward")[before]);
            Eq(raw["body"], Map("base64", "AAH+/w=="), "base64");
            Eq(Descriptor.AsMap(raw["headers"])["content-type"], "application/octet-stream", "content-type");

            before = fake.Calls("/v1/forward").Count;
            h.Must("http://api.test/up", Map("method", "PUT", "body", Encoding.UTF8.GetBytes("{\"a\":1}")));
            Dictionary<string, object> text = EnvOf(fake.Calls("/v1/forward")[before]);
            Eq(text["body"], "{\"a\":1}", "bytes that are UTF-8 stay text");
            Check(!Descriptor.AsMap(text["headers"]).ContainsKey("content-type"),
                "bytes go untyped, as the SDK's fetcher sends them");
            Eq(direct.Count, 0, "nothing goes direct");
        });

        TestCase("attach: bytes go directly past a proxy that does not carry body", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(null);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            byte[] body = { 0xff, 0xfe };
            h.Must("http://api.test/up", Map("method", "PUT", "body", body));
            h.Must("http://api.test/up", Map("method", "PUT", "body", body));
            Eq(direct.Count, 2, "both direct");
            Eq(fake.Calls("/v1/forward").Count, 0, "the proxy never sees it");
            Check(ReferenceEquals(body, direct[0].Def["body"]), "the SDK's body goes as it was");
            Eq(WarnsWith(st, "is not text"), 1, Shown(Warns(st)));
        });

        TestCase("attach: a stream is carried by no proxy", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = Always(CarriesBinding()));
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            var body = new MemoryStream(new byte[] { 1 });
            h.Must("http://api.test/up", Map("method", "PUT", "body", body));
            Eq(direct.Count, 1, "direct");
            Eq(fake.Calls("/v1/forward").Count, 0, "not forwarded");
            Eq(body.Position, 0, "the stream goes unread");
            Eq(WarnsWith(st, "neither text nor bytes"), 1, Shown(Warns(st)));
        });

        TestCase("attach: a text body travels with the type the sdk's fetcher gives it", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(null);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            Func<int, Dictionary<string, object>> headersOf =
                at => Descriptor.AsMap(EnvOf(fake.Calls("/v1/forward")[at])["headers"]);

            h.Must("http://api.test/form", Map("method", "POST", "body", "a=1"));
            Eq(EnvOf(fake.Calls("/v1/forward")[0])["body"], "a=1", "the text");
            Eq(headersOf(0)["content-type"], "application/json; charset=utf-8", "typed as StringContent types it");

            h.Must("http://api.test/form", Map("method", "POST",
                "headers", Map("Content-Type", "text/plain"), "body", "a=1"));
            Dictionary<string, object> own = headersOf(1);
            own.Remove("authorization");
            Eq(own, Map("Content-Type", "text/plain"), "the request's own type, as named");

            h.Must("http://api.test/x", Map("method", "POST", "body", ""));
            Check(!headersOf(2).ContainsKey("content-type"), "an empty body is sent with no content");

            h.Must("http://api.test/x", Map("method", "POST"));
            Check(!headersOf(3).ContainsKey("content-type"), "no body, no type");
            Eq(direct.Count, 0, "nothing direct");
        });

        TestCase("attach: what a forward carries follows the renewed binding", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f =>
            {
                f.Binding = n => 1 == n ? CarriesBinding()
                    : Map("state", "approved", "resolve", "library", "ttlSeconds", 300);
                f.Forward = (env, call, n) => ReplyWith(404, WireFailure("station_no_session", "gone"));
            });
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            Until("a session", 3000, SessionsOf(st));
            Dictionary<string, object> res = h.Must("http://api.test/x?key=" + Qp((string)h.Options["apikey"]));
            Eq(BodyText(res), "direct", "direct");
            Eq(fake.Calls("/v1/forward").Count, 1, "the renewed proxy does not carry url, "
                + "so the second attempt never reaches it");
            Eq(direct.Select(one => one.Url).ToList(), Vals("http://api.test/x?key=" + AttachValue), "direct urls");
            Eq(WarnsWith(st, "goes in the URL"), 1, Shown(Warns(st)));
        });

        TestCase("attach: a status with no body gets an empty one", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Forward = (env, call, n) => ReplyWith(200, "", "Station-Status", "204"));
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            Harness h = BoundAcme(st, new List<Direct>());
            Dictionary<string, object> res = h.Must("http://api.test/x", Map("method", "DELETE"));
            Eq(res["status"], 204, "status");
            Check(res["body"] is string, "text, as the fetcher reads an answer that is not raw");
            Eq(BodyText(res), "", "empty body");
        });

        TestCase("attach: an empty raw success is an empty stream, as the sdk's fetcher gives one", () =>
        {
            foreach (int empty in new[] { 204, 205 })
            {
                Raw r = RawSetup(f => f.Forward = (env, call, n) =>
                    ReplyWith(200, "ignored", "Station-Status", empty.ToString(CultureInfo.InvariantCulture)));
                Dictionary<string, object> res = r.H.Must("http://api.test/x", null, r.Op);
                Eq(res["status"], empty, "status");
                object body = res["body"];
                Check(body is Stream, empty + ": a stream, not " + (body?.GetType().Name ?? "null"));
                Check(!res.ContainsKey("json"), empty + ": no json, as the fetcher's raw answer has none");
                Eq(BodyText(res), "", empty + ": empty, whatever follows the status");
                Eq(Sizes(r.St), Vals(0), empty + ": bytes");
                Until(empty + ": no connection held", 3000, () => 0 == r.Fake.OpenConnections());
                Eq(r.Direct.Count, 0, empty + ": none direct");
            }
        });

        TestCase("attach: an answer is decoded as the sdk's fetcher decodes its own", () =>
        {
            WithToken(AttachToken);
            var bodies = new List<Reply>
            {
                ReplyWith(200, new byte[] { 0xef, 0xbb, 0xbf, 0x61 }, "Station-Status", "200"),
                ReplyWith(200, new byte[] { 0x61, 0xff }, "Station-Status", "200"),
                ReplyWith(200, new byte[] { 0xe9 }, "Station-Status", "200",
                    "Station-Up-Content-Type", "text/plain; charset=iso-8859-1"),
            };
            FakeProxy fake = Fake(f => f.Forward = (env, call, n) => bodies[n - 1]);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            Harness h = BoundAcme(st, new List<Direct>());
            Eq(BodyText(h.Must("http://api.test/x")), "a", "a byte order mark is read, not kept");
            Eq(BodyText(h.Must("http://api.test/x")), "a\ufffd", "malformed bytes replaced");
            Eq(BodyText(h.Must("http://api.test/x")), "é", "the charset named");
        });

        TestCase("attach: bytes through the proxy are what was read, unless the upstream declared them", () =>
        {
            WithToken(AttachToken);
            var bodies = new List<Reply>
            {
                ReplyWith(200, "{\"a\":\"café\"}", "Station-Status", "200"),
                ReplyWith(200, "short", "Station-Status", "200", "Station-Up-Content-Length", "99"),
                ReplyWith(200, new byte[] { 0xff, 0xfe }, "Station-Status", "200"),
            };
            FakeProxy fake = Fake(f => f.Forward = (env, call, n) => bodies[n - 1]);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            Harness h = BoundAcme(st, new List<Direct>());
            for (int at = 0; at < 3; at++)
            {
                h.Must("http://api.test/x");
            }
            Eq(Sizes(st), Vals(13, 99, 2), "read, then declared, then bytes whose text is longer");
        });

        TestCase("attach: a raw answer reaches the sdk as a stream it reads in parts", () =>
        {
            Raw r = RawSetup(null);
            Dictionary<string, object> res = r.H.Must("http://api.test/x", null, r.Op);
            Eq(res["status"], 201, "status");
            Check(1 <= r.Fake.OpenConnections(), "the relayed answer holds its connection");
            var body = (Stream)res["body"];
            byte[] four = ReadN(body, 4);
            Eq(Encoding.UTF8.GetString(four), "{\"ec", "first part");
            Eq(HttpEvents(r.St).Count, 0, "counted as the SDK reads it");
            var out_ = new StringBuilder(Encoding.UTF8.GetString(four));
            var five = new byte[5];
            for (int got = body.Read(five, 0, 5); 0 < got; got = body.Read(five, 0, 5))
            {
                out_.Append(Encoding.UTF8.GetString(five, 0, got));
            }
            Eq(out_.ToString(), "{\"echo\":\"http://api.test/x\"}", "whole");
            Eq(Sizes(r.St), Vals(out_.Length), "bytes");
            Eq(body.ReadByte(), -1, "the end stays the end");
            Until("the relayed connection closed", 3000, () => 0 == r.Fake.OpenConnections());
            r.H.Done(r.Op, "note", "load");
            Eq(HttpEvents(r.St).Count, 1, "one event");
            Eq(r.Direct.Count, 0, "none direct");
        });

        TestCase("attach: a whole read of a raw answer ends its connection", () =>
        {
            Raw r = RawSetup(null);
            Dictionary<string, object> res = r.H.Must("http://api.test/y", null, r.Op);
            var into = new MemoryStream();
            ((Stream)res["body"]).CopyTo(into);
            Eq(Encoding.UTF8.GetString(into.ToArray()), "{\"echo\":\"http://api.test/y\"}", "whole");
            Eq(Sizes(r.St), Vals(into.Length), "bytes");
            Until("the relayed connection closed", 3000, () => 0 == r.Fake.OpenConnections());
            Eq(r.Direct.Count, 0, "none direct");
        });

        TestCase("attach: a raw answer is counted however the sdk reads it", () =>
        {
            string lines = "one\ntwo\nthree\nfour\nfive\nsix\n";
            Raw r = RawSetup(f => f.Forward = (env, call, n) => ReplyWith(200, lines, "Station-Status", "200"));
            var body = (Stream)r.H.Must("http://api.test/x", null, r.Op)["body"];
            var got = new StringBuilder();
            got.Append((char)body.ReadByte());
            var into = new byte[4];
            int n1 = body.Read(into, 1, 3);
            got.Append(Encoding.UTF8.GetString(into, 1, n1));
            var three = new byte[3];
            int n2 = body.Read(new Span<byte>(three));
            got.Append(Encoding.UTF8.GetString(three, 0, n2));
            var two = new byte[2];
            int n3 = body.ReadAsync(new Memory<byte>(two)).AsTask().GetAwaiter().GetResult();
            got.Append(Encoding.UTF8.GetString(two, 0, n3));
            var one = new byte[1];
            int n4 = body.ReadAsync(one, 0, 1).GetAwaiter().GetResult();
            got.Append(Encoding.UTF8.GetString(one, 0, n4));
            Eq(HttpEvents(r.St).Count, 0, "not before the end");
            using (var reader = new StreamReader(body, Encoding.UTF8))
            {
                got.Append(reader.ReadToEnd());
            }
            Eq(got.ToString(), lines, "the text");
            Eq(Sizes(r.St), Vals(lines.Length), "bytes");
            Until("the relayed connection closed", 3000, () => 0 == r.Fake.OpenConnections());
            Eq(r.Direct.Count, 0, "none direct");
        });

        TestCase("attach: a raw answer that ends its connection ends it when closed part-read", () =>
        {
            Raw r = RawSetup(f =>
            {
                f.Stall.Add("/v1/forward");
                f.Closes = true;
            });
            var body = (Stream)r.H.Must("http://api.test/x", null, r.Op)["body"];
            Eq(Encoding.UTF8.GetString(ReadN(body, 4)), "{\"ec", "first part");
            body.Dispose();
            // Drained first, the connection would outlast the close by the drain timeout.
            Until("the relayed connection cut", 1000, () => r.Fake.WasCut("/v1/forward"));
            Eq(Sizes(r.St), Vals(4), "bytes");
        });

        TestCase("attach: closing a raw answer ends a read waiting on it", () =>
        {
            Raw r = RawSetup(f => f.Stall.Add("/v1/forward"));
            var body = (Stream)r.H.Must("http://api.test/x", null, r.Op)["body"];
            Eq(Encoding.UTF8.GetString(ReadN(body, 4)), "{\"ec", "first part");
            var reader = new Thread(() =>
            {
                try
                {
                    body.Read(new byte[10], 0, 10);
                }
                catch (Exception)
                {
                }
            }) { IsBackground = true };
            reader.Start();
            Pause(200);
            var closer = new Thread(() =>
            {
                try
                {
                    body.Dispose();
                }
                catch (Exception)
                {
                }
            }) { IsBackground = true };
            closer.Start();
            Check(closer.Join(3000), "the close returns");
            Check(reader.Join(3000), "the read ends");
            Until("the relayed connection cut", 3000, () => r.Fake.WasCut("/v1/forward"));
        });

        TestCase("attach: a caller's cancellation fails a raw answer's next read", () =>
        {
            var signal = new CancellationTokenSource();
            Cleanup(signal.Dispose);
            Raw r = RawSetup(f => f.Stall.Add("/v1/forward"));
            var body = (Stream)r.H.Must("http://api.test/x", Map("signal", signal.Token), r.Op)["body"];
            Eq(Encoding.UTF8.GetString(ReadN(body, 4)), "{\"ec", "first part");
            signal.Cancel();
            Exception failed = null;
            try
            {
                body.Read(new byte[10], 0, 10);
            }
            catch (Exception err)
            {
                failed = err;
            }
            // A disposed answer can read as ended, which would pass a cut body for a whole one.
            Check(failed is IOException, "the next read fails rather than ends: " + failed);
            Eq(failed.Message, "request aborted", "message");
            Until("the relayed connection cut", 3000, () => r.Fake.WasCut("/v1/forward"));
            Eq(r.St.Status()["mode"], "attached", "attached");
        });

        TestCase("attach: warm never resolves an r2 secret in process", () =>
        {
            WithToken("");
            Station st = AttachStation(null, null, null, Map(
                "acme", Map("resolve", "proxy"), "acme$later", Map("resolve", "proxy")));
            BoundAcme(st, new List<Direct>());
            Eq(st.Warm(new List<string> { "acme", "acme$later" }),
                Map("warmed", Vals(), "missed", Vals("acme", "acme$later")),
                "the memory store holds ACME_APIKEY, so a local resolution would have warmed it");
        });

        TestCase("attach: warm reports an r2 instance warm once the proxy holds a grant", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = n => Map("state", "approved",
                "resolve", "proxy", "ttlSeconds", 300, "grant", "g" + n, "grantTtlSeconds", 900));
            Station st = AttachStation(fake.Url, null, null, ViaProxy());
            BoundAcme(st, new List<Direct>());
            Eq(st.Warm(new List<string> { "acme" }), Map("warmed", Vals("acme"), "missed", Vals()), "warm");
            Eq(fake.Calls("/v1/forward").Count, 0, "nothing is sent");
        });

        TestCase("attach: warm reports an r2 instance missed while its approval is pending", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = Always(Map("state", "pending",
                "resolve", "library", "ttlSeconds", 300)));
            Station st = AttachStation(fake.Url, null, null, ViaProxy());
            BoundAcme(st, new List<Direct>());
            Eq(st.Warm(new List<string> { "acme" }), Map("warmed", Vals(), "missed", Vals("acme")),
                "a session without a grant is not warm");
            Check(0 < fake.Calls("/v1/register").Count, "it registered");
        });

        TestCase("attach: an auto station reattaches once the proxy is back", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Closes = true);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            Until("a session", 3000, SessionsOf(st));
            fake.Stop();
            h.Must("http://api.test/x");
            Eq(st.Status()["mode"], "solo", "solo");

            FakeProxy back = Fake(f => f.Port = fake.Port);
            Pause(1100);
            h.Must("http://api.test/x");
            Until("attached again", 3000, AttachedOf(st));
            Until("a session again", 3000, SessionsOf(st));
            Eq(h.Must("http://api.test/x")["status"], 201, "through the proxy");
            Eq(direct.Count, 2, "only the operations before reattaching go direct");
            Check(0 < back.Calls("/v1/forward").Count, "the proxy that came back forwards");
        });

        TestCase("attach: a failed reprobe waits out the next backoff", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Closes = true);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            Harness h = BoundAcme(st, new List<Direct>());
            Until("a session", 3000, SessionsOf(st));
            fake.Stop();
            h.Must("http://api.test/x");
            Eq(st.Status()["mode"], "solo", "solo");

            FakeProxy back = Fake(f =>
            {
                f.Proof = "wrong";
                f.Port = fake.Port;
            });
            Pause(1100);
            h.Must("http://api.test/x");
            Until("one failed reprobe", 3000, () => 1 == back.Calls("/v1/health").Count
                && "solo".Equals(ProxyOf(st)["state"]));
            Pause(1100);
            for (int at = 0; at < 5; at++)
            {
                h.Must("http://api.test/x");
            }
            Pause(100);
            Eq(back.Calls("/v1/health").Count, 1, "the next probe waits for the doubled backoff");
        });

        TestCase("attach: heartbeats keep an idle session inside a short ttl", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = Always(Map("state", "approved",
                "resolve", "library", "ttlSeconds", 0.3)));
            Station st = AttachStation(fake.Url, null, null, null);
            BoundAcme(st, new List<Direct>());
            Until("a session", 3000, SessionsOf(st));
            Until("two heartbeats", 2000, () => 2 <= fake.Calls("/v1/events").Count(call =>
                0 == call.Body.Length && "s1" == call.Get("station-session")));
        });

        TestCase("attach: a heartbeat comes every third of the ttl", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = Always(Map("state", "approved",
                "resolve", "library", "ttlSeconds", 3)));
            Station st = AttachStation(fake.Url, null, null, null);
            BoundAcme(st, new List<Direct>());
            Until("a session", 3000, SessionsOf(st));
            Until("a heartbeat inside two seconds", 2000, () => 1 <= fake.Calls("/v1/events").Count(call =>
                0 == call.Body.Length && "s1" == call.Get("station-session")));
        });

        TestCase("attach: a batch the proxy answers 404 registers its session again", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Events = n => 1 == n ? 404 : 200);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            Eq(h.Must("http://api.test/x")["status"], 201, "through the proxy");
            Until("a second registration", 3000, () => 2 == fake.Calls("/v1/register").Count);
            Until("a session", 3000, SessionsOf(st));
            Check(0 < Convert.ToInt64(Descriptor.AsMap(ProxyOf(st)["events"])["dropped"]),
                "its batch is dropped");
            Eq(h.Must("http://api.test/x")["status"], 201, "the next operation goes through");
            Eq(SessionsSeen(fake.Calls("/v1/forward")), Vals("s1", "s2"), "under the new session");
            Eq(direct.Count, 0, "nothing goes around the proxy");
            Check(AttachedOf(st)(), "still attached");
        });

        TestCase("attach: a batch lost on the way is counted as dropped", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.CutShort.Add("/v1/events"));
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            Until("a session", 3000, SessionsOf(st));
            Eq(h.Must("http://api.test/x")["status"], 201, "through the proxy");
            Until("a batch dropped", 3000, () =>
                0 < Convert.ToInt64(Descriptor.AsMap(ProxyOf(st)["events"])["dropped"]));
            Check(AttachedOf(st)(), "still attached");
            Eq(direct.Count, 0, "nothing goes around the proxy");
        });

        TestCase("attach: every call asks the proxy to close its connection", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(null);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            Harness h = BoundAcme(st, new List<Direct>());
            Until("a session", 3000, SessionsOf(st));
            Eq(h.Must("http://api.test/x")["status"], 201, "through the proxy");
            Until("a batch", 3000, () => 0 < fake.Calls("/v1/events").Count);
            foreach (string path in new[] { "/v1/health", "/v1/register", "/v1/forward", "/v1/events" })
            {
                Check(0 < fake.Calls(path).Count, path + " was called");
                foreach (var call in fake.Calls(path))
                {
                    Eq(call.Get("connection"), "close", path + " asks to close");
                }
            }
        });

        TestCase("attach: the event queue keeps the newest thousand, and counts what it drops", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(null);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            // A mock transport's request is never forwarded, and its event waits for a session.
            for (int at = 0; at < 1100; at++)
            {
                st.Transport("unbound", "http://api.test/x", Map("method", "GET"), false, null,
                    (url, def) => Map("status", 200, "headers", Map(), "body", ""));
            }
            Eq(ProxyOf(st)["events"], Map("queued", 1000, "dropped", 100), "held for a session");
        });

        TestCase("attach: a create clone registers as the declared instance", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = Always(Map("state", "approved",
                "resolve", "proxy", "ttlSeconds", 300, "grant", "g1", "grantTtlSeconds", 900)));
            Station.ResetFactories();
            Cleanup(Station.ResetFactories);
            Station.Provide("acme", new Factory(AttachSdkConfig("acme"), options => new AcmeSdk(options)));
            Station st = AttachStation(fake.Url, null, null, Map("acme$prod", Map("resolve", "proxy")));
            var client = (AcmeSdk)st.Create("acme$prod");
            var res = (Dictionary<string, object>)client.Fetch("http://api.test/x");
            Eq(res["status"], 201, "status");
            var reg = (Dictionary<string, object>)Json.Parse(fake.Calls("/v1/register")[0].Body);
            Eq(reg["instance"], "acme$prod", "registered as the declared instance");
            Eq(fake.Calls("/v1/forward")[0].Get("station-plugin"), "acme$prod", "forwarded as the declared instance");
            Eq(st.Plugins().Select(plugin => plugin["name"]).ToList(), Vals("acme$1"),
                "the clone runs under its own tag");
            Eq(client.Direct.Count, 0, "none direct");
        });

        TestCase("attach: a probe that stalls after its headers fails at its deadline", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Stall.Add("/v1/health"));
            Station st = AttachStation(fake.Url, null, null, null);
            Until("solo", 3000, SoloOf(st));
            Eq(WarnsOnce(st, 1), Vals("proxy absent (not found: timed out); running solo"), "warns");
            Until("the probe cut", 3000, () => fake.WasCut("/v1/health"));
        });

        TestCase("attach: a probe answered on a closing connection fails at its deadline", () =>
        {
            // A byte comes sooner than any read timeout, so only the deadline ends it.
            WithToken(AttachToken);
            FakeProxy fake = Fake(f =>
            {
                f.Trickle.Add("/v1/health");
                f.Closes = true;
            });
            Station st = AttachStation(fake.Url, null, null, null);
            Until("solo", 3000, SoloOf(st));
            Eq(WarnsOnce(st, 1), Vals("proxy absent (not found: timed out); running solo"), "warns");
            Until("the probe cut", 3000, () => fake.WasCut("/v1/health"));
        });

        TestCase("attach: a probe that gets no answer at all fails at its deadline", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Silent.Add("/v1/health"));
            Station st = AttachStation(fake.Url, null, null, null);
            Until("solo", 3000, SoloOf(st));
            Eq(WarnsOnce(st, 1), Vals("proxy absent (not found: timed out); running solo"), "warns");
            Until("the probe cut", 3000, () => fake.WasCut("/v1/health"));
        });

        TestCase("attach: a registration that stalls detaches at its deadline", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Stall.Add("/v1/register"));
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            BoundAcme(st, new List<Direct>());
            Until("solo", 7000, SoloOf(st));
            Until("the warning", 3000, () => Warns(st).Contains("proxy absent (lost: timed out); running solo"));
            Until("the registration cut", 3000, () => fake.WasCut("/v1/register"));
        });

        TestCase("attach: a registration the proxy refuses detaches, naming why", () =>
        {
            WithToken(AttachToken);
            var cases = new List<Tuple<Reply, string>>
            {
                Tuple.Create(ReplyWith(400, WireFailure("station_register_invalid", "bad descriptor")),
                    "station_register_invalid"),
                Tuple.Create(ReplyWith(500, "down"), "status 500"),
            };
            foreach (Tuple<Reply, string> one in cases)
            {
                FakeProxy fake = Fake(f => f.Register = n => one.Item1);
                Station st = AttachStation(fake.Url, null, null, null);
                Until("attached", 3000, AttachedOf(st));
                BoundAcme(st, new List<Direct>());
                Until("solo", 3000, SoloOf(st));
                Eq(WarnsOnce(st, 1), Vals("proxy absent (register refused: " + one.Item2 + "); running solo"),
                    one.Item2);
            }
        });

        TestCase("attach: a signal cancelled before the call opens no connection", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(null);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            Until("a session", 3000, SessionsOf(st));
            var signal = new CancellationTokenSource();
            Cleanup(signal.Dispose);
            signal.Cancel();
            Exception thrown = null;
            try
            {
                h.Send("http://api.test/x", Map("signal", signal.Token), null);
            }
            catch (Exception err)
            {
                thrown = err;
            }
            Eq(null == thrown ? null : thrown.Message, "fetch: request aborted", "aborted");
            Pause(300);
            Eq(fake.Calls("/v1/forward").Count, 0, "nothing is sent");
            Until("no connection without a call", 3000, () => fake.Accepted() == fake.All().Count);
            Eq(direct.Count, 0, "nothing direct");
            Eq(st.Status()["mode"], "attached", "attached");
        });

        TestCase("attach: a caller's cancellation leaves the link attached", () =>
        {
            // A forward the signal outlived is no lost proxy.
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Hold.Add(1));
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            var direct = new List<Direct>();
            Harness h = BoundAcme(st, direct);
            Until("a session", 3000, SessionsOf(st));

            var signal = new CancellationTokenSource();
            Cleanup(signal.Dispose);
            object done = null;
            var sender = new Thread(() =>
            {
                try
                {
                    done = h.Send("http://api.test/x", Map("signal", signal.Token), null);
                }
                catch (Exception err)
                {
                    done = err;
                }
            }) { IsBackground = true };
            sender.Start();
            Until("the forward", 3000, () => 0 < fake.Calls("/v1/forward").Count);
            signal.Cancel();
            fake.Release();
            Check(sender.Join(10000), "the send ended");
            Check(done is Exception && !(done is StationError),
                "a cancellation raises as the SDK's own does: " + done);
            var err = (Exception)done;
            Eq(err.Message, "fetch: request aborted", "message");
            Check(err.InnerException is OperationCanceledException, "the cause is a cancellation");
            Eq(st.Status()["mode"], "attached", "attached");
            Eq(((IList)ProxyOf(st)["sessions"]).Count, 1, "the session stays");
            Eq(h.Must("http://api.test/x")["status"], 201, "the next goes through");
            Eq(direct.Count, 0, "nothing goes around the proxy");
            foreach (string warn in Warns(st))
            {
                Check(!warn.StartsWith("proxy absent", StringComparison.Ordinal), warn);
            }
        });

        TestCase("attach: an approval given after registering takes effect at the next operation", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = n => 1 == n
                ? Map("state", "pending", "resolve", "library", "ttlSeconds", 300)
                : Map("state", "approved", "resolve", "proxy", "ttlSeconds", 300,
                    "grant", "g2", "grantTtlSeconds", 900));
            Station st = AttachStation(fake.Url, null, null, ViaProxy());
            Harness h = BoundAcme(st, new List<Direct>());
            Until("a session", 3000, SessionsOf(st));
            Eq(h.Must("http://api.test/x")["status"], 201, "status");
            Eq(fake.Calls("/v1/forward")[0].Get("station-grant"), "g2", "the new grant");
        });

        TestCase("attach: a session polls its policy from the binding's version and registers again once it moves", () =>
        {
            WithToken(AttachToken);
            var polled = new System.Collections.Concurrent.ConcurrentQueue<List<object>>();
            var approved = new ManualResetEventSlim(false);
            FakeProxy fake = Fake(f =>
            {
                f.Binding = n => Map("state", 1 == n ? "pending" : "approved", "resolve", "library",
                    "ttlSeconds", 300, "version", n);
                f.Policy = (instance, version, n) =>
                {
                    polled.Enqueue(new List<object> { instance, version });
                    return 1 == n && approved.Wait(5000) ? Map("version", 2) : null;
                };
            });
            Station st = AttachStation(fake.Url, null, null, null);
            BoundAcme(st, new List<Direct>());
            Until("a poll", 3000, () => 1 == polled.Count);
            Eq(States(st), Vals("pending"), "pending");
            approved.Set();
            Until("a poll from the version that moved", 3000, () => 2 == polled.Count);
            Eq(polled.ToList(), Vals(Vals("acme", 1), Vals("acme", 2)), "the polls");
            Eq(States(st), Vals("approved"), "approved");
            Until("the session the old policy bound is ended", 3000, Ended(fake, "s1"));
            Eq(fake.Cuts(), Vals(), "nothing cut");
            var watch = Stopwatch.StartNew();
            st.Close();
            Check(watch.ElapsedMilliseconds < 1000, "close waits on no poll");
            Until("close ended the held poll", 1000, () => 1 == fake.Cuts().Count);
            Eq(fake.Cuts(), Vals("/v1/policy/acme"), "the held poll is cut");
        });

        TestCase("attach: a poll answered at the same version is held again and one that fails waits for the heartbeat", () =>
        {
            foreach (string how in new[] { "refused", "cut short" })
            {
                WithToken(AttachToken);
                Dictionary<string, object> failed = "refused" == how ? Map("status", 500) : Map("cut", true);
                var polled = new System.Collections.Concurrent.ConcurrentQueue<double>();
                FakeProxy fake = Fake(f =>
                {
                    f.Binding = Always(Map("state", "approved", "resolve", "library", "ttlSeconds", 300,
                        "version", 4));
                    f.Policy = (instance, version, n) =>
                    {
                        polled.Enqueue(version);
                        if (3 > n)
                        {
                            return Map("version", version);
                        }
                        return 3 == n ? failed : null;
                    };
                });
                Station st = AttachStation(fake.Url, null, null, null);
                BoundAcme(st, new List<Direct>());
                Until("three polls, " + how, 3000, () => 3 == polled.Count);
                Pause(400);
                Eq(polled.ToList(), Vals(4, 4, 4), "nothing polls again before the heartbeat, " + how);
                Eq(fake.Calls("/v1/register").Count, 1, "an unmoved version registers nothing, " + how);
                Eq(st.Status()["mode"], "attached", "a failed poll is not a lost proxy, " + how);
                st.Close();
            }
        });

        TestCase("attach: the heartbeat starts a refused poll again", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f =>
            {
                f.Binding = Always(Map("state", "approved", "resolve", "library", "ttlSeconds", 0.6,
                    "version", 1));
                f.Policy = (instance, version, n) => Map("status", 500);
            });
            Station st = AttachStation(fake.Url, null, null, null);
            BoundAcme(st, new List<Direct>());
            Until("three polls", 2000, () => 3 <= fake.Calls("/v1/policy/acme").Count);
        });

        TestCase("attach: losing the proxy ends the held poll", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f =>
            {
                f.Binding = Always(Map("state", "approved", "resolve", "library", "ttlSeconds", 300,
                    "version", 1));
                f.Forward = (env, call, n) => ReplyWith(401, WireFailure("station_token_allow", "no"));
            });
            Station st = AttachStation(fake.Url, null, null, null);
            Harness h = BoundAcme(st, new List<Direct>());
            Until("a poll", 3000, () => 1 == fake.Calls("/v1/policy/acme").Count);
            h.Must("http://api.test/x");
            Eq(st.Status()["mode"], "solo", "mode");
            Until("the poll is cut", 1000, () => 1 == fake.Cuts().Count);
            Eq(fake.Cuts(), Vals("/v1/policy/acme"), "the poll is cut");
        });

        TestCase("attach: a held poll keeps no program open", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Binding = Always(Map("state", "approved", "resolve", "library",
                "ttlSeconds", 300, "version", 1)));
            var run = new ProcessStartInfo(Environment.ProcessPath)
            {
                RedirectStandardInput = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
            };
            if ("dotnet" == Path.GetFileNameWithoutExtension(Environment.ProcessPath))
            {
                run.ArgumentList.Add(Assembly.GetEntryAssembly().Location);
            }
            run.ArgumentList.Add("--held-child");
            run.Environment["HOME"] = Environment.GetEnvironmentVariable("HOME");
            run.Environment["VOXGIG_STATION_URL"] = fake.Url;
            using (Process child = Process.Start(run))
            {
                var out_ = child.StandardOutput.ReadToEndAsync();
                var err = child.StandardError.ReadToEndAsync();
                try
                {
                    Until("a poll", 10000, () => 1 == fake.Calls("/v1/policy/acme").Count);
                    child.StandardInput.Close();
                    Check(child.WaitForExit(5000), "the program ended with its poll held");
                    Eq(child.ExitCode, 0, "it ended cleanly: " + err.Result);
                }
                finally
                {
                    if (!child.HasExited)
                    {
                        child.Kill();
                    }
                }
            }
        });

        TestCase("attach: an IPv6 literal reaches the proxy", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake;
            try
            {
                fake = Fake(f => f.Host = IPAddress.IPv6Loopback);
            }
            catch (SocketException err)
            {
                throw new SkipCase("::1 cannot bind (" + err.Message + ")");
            }
            Station st = AttachStation("http://[::1]:" + fake.Port, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            Harness h = BoundAcme(st, new List<Direct>());
            Eq(h.Must("http://api.test/x")["status"], 201, "through the proxy");
        });

        TestCase("attach: status names the proxy and its sessions, and close ends them", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(null);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            BoundAcme(st, new List<Direct>());
            Until("a session", 3000, SessionsOf(st));
            Dictionary<string, object> proxy = ProxyOf(st);
            Eq(proxy["url"], fake.Url, "url");
            Eq(proxy["state"], "attached", "state");
            Eq(proxy["sessions"], Vals(Map("instance", "acme", "state", "approved", "resolve", "library")),
                "sessions");
            st.Close();
            Eq(ProxyOf(st)["state"], "closed", "closed");
            Eq(fake.Calls("/v1/session").Count, 1, "the session ended");
        });

        TestCase("attach: close sends the events queued behind a batch in flight", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Delay = (path, body, n) =>
                "/v1/events" == path && body.Contains("/one", StringComparison.Ordinal) ? 400 : 0);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            Harness h = BoundAcme(st, new List<Direct>());
            Until("a session", 3000, SessionsOf(st));
            h.Must("http://api.test/one");
            Until("the first batch", 3000, () => fake.PostedPaths().Contains("/one"));
            h.Must("http://api.test/two");
            st.Close();
            Eq(fake.PostedPaths(), Vals("/one", "/two"), "posted");
        });

        TestCase("attach: a session that registers while the link closes is ended", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Delay = (path, body, n) => "/v1/register" == path && 2 == n ? 200 : 0);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            BoundAcme(st, new List<Direct>());
            Until("a session", 3000, SessionsOf(st));
            BoundNamed(st, "beta", new List<Direct>());
            Until("the second registration", 3000, () => 2 == fake.Calls("/v1/register").Count);
            st.Close();
            List<string> ended = fake.Calls("/v1/session").Select(call => call.Method + " " + call.Get("station-session"))
                .OrderBy(one => one, StringComparer.Ordinal).ToList();
            Eq(ended, Vals("DELETE s1", "DELETE s2"), "both sessions ended");
        });

        TestCase("attach: a registration that settles while the link closes posts its events, then ends", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Delay = (path, body, n) => "/v1/register" == path && 2 == n ? 300 : 0);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            BoundAcme(st, new List<Direct>());
            Until("a session", 3000, SessionsOf(st));
            BoundNamed(st, "beta", new List<Direct>());
            Until("the second registration", 3000, () => 2 == fake.Calls("/v1/register").Count);
            var started = Stopwatch.StartNew();
            st.Close();
            Check(started.ElapsedMilliseconds < 1000, "close took " + started.ElapsedMilliseconds + "ms");
            var seen = fake.All();
            var under = Enumerable.Range(0, seen.Count).Where(i => "s2" == seen[i].Get("station-session")).ToList();
            int posted = under.Where(i => "/v1/events" == seen[i].Path).DefaultIfEmpty(-1).First();
            int ended = under.Where(i => "/v1/session" == seen[i].Path).DefaultIfEmpty(-1).First();
            Check(-1 < posted && posted < ended, "posted at " + posted + ", ended at " + ended);
            List<string> queued = st.Events().Where(ev => "beta".Equals(ev.GetValueOrDefault("plugin")))
                .Select(ev => ev["kind"] + " " + ev["plugin"]).ToList();
            Check(queued.Contains("construct beta"), "beta queued " + string.Join(", ", queued));
            List<string> got = seen[posted].Body.Split('\n').Where(line => 0 < line.Length)
                .Select(line => (Dictionary<string, object>)Json.Parse(line))
                .Select(ev => ev["kind"] + " " + ev["plugin"]).ToList();
            Eq(got, queued, "posted under s2");
        });

        TestCase("attach: an event queued while the link closes starts no flush", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(f => f.Delay = (path, body, n) => "/v1/session" == path ? 600 : 0);
            Station st = AttachStation(fake.Url, null, null, null);
            Until("attached", 3000, AttachedOf(st));
            Harness h = BoundAcme(st, new List<Direct>());
            Until("a session", 3000, SessionsOf(st));
            var closing = new Thread(st.Close);
            closing.Start();
            Until("the close's end of the session", 3000, () => 0 < fake.Calls("/v1/session").Count);
            h.Must("http://api.test/late");
            closing.Join();
            Check(!fake.PostedPaths().Contains("/late"), "no flush carries /late");
        });

        TestCase("attach: a program that attaches ends when its own work does", () =>
        {
            WithToken(AttachToken);
            FakeProxy fake = Fake(null);
            var run = new ProcessStartInfo(Environment.ProcessPath)
            {
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
            };
            if ("dotnet" == Path.GetFileNameWithoutExtension(Environment.ProcessPath))
            {
                run.ArgumentList.Add(Assembly.GetEntryAssembly().Location);
            }
            run.ArgumentList.Add("--attach-child");
            run.Environment["HOME"] = Environment.GetEnvironmentVariable("HOME");
            run.Environment["VOXGIG_STATION_URL"] = fake.Url;
            using (Process child = Process.Start(run))
            {
                var err = child.StandardError.ReadToEndAsync();
                string out_ = child.StandardOutput.ReadToEnd();
                // A foreground thread of the link's would hold it open for good.
                if (!child.WaitForExit(60000))
                {
                    child.Kill();
                    throw new InvalidOperationException("station: check failed: the child never ended");
                }
                Eq(child.ExitCode, 0, "it ended cleanly: " + err.Result);
                Eq(out_.Trim(), "201", "its operation went through the proxy");
            }
            Check(0 < fake.Calls("/v1/register").Count, "it held a session");
        });

        TestCase("attach: the proof is HMAC-SHA256 of the nonce, keyed by the token, in hex", () =>
        {
            Eq(Attach.Proof("tok-1", "0123456789abcdef"),
                "54cca52dcfe7a3e5d997c6c5e7641d793e4899ecf732afcd991b7a1ce8767ea9", "the proof");
            Eq(Attach.Proof("té", "né"),
                "d5f235e5b14c8291a022e0b480a8db119da5ff14a4c172c3d383513e1db72d0e", "as UTF-8");
            Eq(Attach.Proof(new string('k', 100), "long key"),
                "5903eedefe0bba3f15b658715e41d71f1848739bddf19e497e968df5723dcd56", "a key past the block");
        });

        TestCase("attach: where the link starts, and what counts as a base", () =>
        {
            Eq(OpeningOf(Attach.OpeningFor("off", "http://ignored", true)), Map("link", "off"), "off");
            Eq(OpeningOf(Attach.OpeningFor("auto", null, false)),
                Map("link", "solo", "url", "http://127.0.0.1:8299", "cause", "not found"), "no token");
            Eq(OpeningOf(Attach.OpeningFor("auto", "http://127.0.0.1:9", true)),
                Map("link", "probing", "url", "http://127.0.0.1:9"), "the variable");
            Eq(OpeningOf(Attach.OpeningFor("require", "", true)),
                Map("link", "probing", "url", "http://127.0.0.1:8299"), "an empty variable");
            Eq(OpeningOf(Attach.OpeningFor("http://h:1", "http://ignored", true)),
                Map("link", "probing", "url", "http://h:1"), "an explicit URL wins");
            foreach (string good in new[] { "https://h", "http://[::1]:9/p/", "http://h:65535" })
            {
                Eq(OpeningOf(Attach.OpeningFor(good, null, true)), Map("link", "probing", "url", good), good);
            }
            foreach (string bad in new[] { "http://", "ftp://h", "http://:8299", "http://user@:8299",
                "http://h:99999", "h:1" })
            {
                Eq(OpeningOf(Attach.OpeningFor(bad, null, true)), Map("link", "solo", "url", bad,
                    "cause", "not found: \"" + bad + "\" is not an http(s) URL"), bad);
            }
        });

        TestCase("attach: the token file is read at each call, trimmed, and only as UTF-8", () =>
        {
            string home = WithToken("");
            Check(null == Attach.ReadToken(), "no file");
            Eq(Attach.TokenPath(), Path.Combine(home, ".voxgig", "station", "token"), "under HOME");
            Directory.CreateDirectory(Path.GetDirectoryName(Attach.TokenPath()));
            var cases = new List<Tuple<byte[], string, string>>
            {
                Tuple.Create(Encoding.UTF8.GetBytes("  tok  "), "tok", "trimmed"),
                Tuple.Create(Encoding.UTF8.GetBytes("\u2028tok\ufeff"), "tok", "trimmed as javascript trims"),
                Tuple.Create(Encoding.UTF8.GetBytes("\u00a0tok\u00a0"), "tok", "a no-break space is trimmed"),
                Tuple.Create(Encoding.UTF8.GetBytes("tok\u0085"), "tok\u0085", "javascript keeps U+0085"),
                Tuple.Create(new byte[] { 0xff, 0x74 }, (string)null, "not UTF-8"),
                Tuple.Create(Encoding.UTF8.GetBytes(" \n\t"), (string)null, "blank"),
                Tuple.Create(Encoding.UTF8.GetBytes("a"), "a", "read"),
                Tuple.Create(Encoding.UTF8.GetBytes("b"), "b", "read again, not kept"),
            };
            foreach (Tuple<byte[], string, string> one in cases)
            {
                File.WriteAllBytes(Attach.TokenPath(), one.Item1);
                Eq(Attach.ReadToken(), one.Item2, one.Item3);
            }
        });

        TestCase("attach: a home that names no folder is still the home", () =>
        {
            string cwd = TempFolder("station-cwd-");
            Cleanup(() => Remove(cwd));
            WriteToken(cwd, "from-the-working-folder");
            File.WriteAllText(Path.Combine(cwd, ".voxgig", "station.json"), "{\"station\":1}");
            string was = Directory.GetCurrentDirectory();
            Directory.SetCurrentDirectory(cwd);
            Cleanup(() => Directory.SetCurrentDirectory(was));
            string missing = Path.Combine(cwd, "no-such-home");
            Environment.SetEnvironmentVariable("HOME", missing);
            Eq(Attach.TokenPath(), Path.Combine(missing, ".voxgig", "station", "token"), "the path");
            Check(null == Attach.ReadToken(), "no token from the working folder");
            Check(null == Profile.FindConfigFile(null), "no station.json from the working folder");
        });

        TestCase("attach: json is written as JSON.stringify writes it", () =>
        {
            Eq(Attach.JsonText(Map("a", 1, "b", 1.5, "c", 2.0, "d", Vals(true, "x\u2028"),
                "e", null, "f", double.NaN)),
                "{\"a\":1,\"b\":1.5,\"c\":2,\"d\":[true,\"x\u2028\"],\"e\":null,\"f\":null}", "json");
            Eq(Attach.JsonText("\"\\\n\u0001"), "\"\\\"\\\\\\n\\u0001\"", "escapes");
            Eq(Attach.JsonText("a\ud800b\udc00\ud83d\ude00"), "\"a\\ud800b\\udc00\ud83d\ude00\"", "a lone surrogate escaped, a pair kept");
        });

        TestCase("attach: text keeps its byte order mark, and numbers print as javascript prints them", () =>
        {
            Eq(Attach.EnvelopeOf("http://h/", "post", null, new byte[] { 0xef, 0xbb, 0xbf, 0x61 }, null)["body"],
                "\ufeffa", "strict UTF-8, the mark kept");
            Check(null == Attach.EnvelopeOf("http://h/", "post", null, new byte[] { 0x61, 0xff }, null),
                "bytes that are not UTF-8 are not text");
            Eq(Attach.EnvelopeOf("http://h/", "post", null, new byte[] { 0x61, 0xff }, Vals("body"))["body"],
                Map("base64", "Yf8="), "and go as base64 where the proxy carries them");
            Dictionary<string, object> env = Attach.EnvelopeOf("http://h/", "get", Map(
                "x-a", 1.0, "x-b", -0.0, "x-c", 1.5, "x-d", 1e20, "x-e", 73786976294838206464.0,
                "x-f", 1e21, "x-g", 7, "x-h", true, "x-i", 1e-6, "x-j", 1e-7, "x-k", -1.5e-6,
                "x-l", 1.5e300, "x-m", 5e-324, "x-n", 123.456, "x-o", Vals(1.0, "a"), "x-p", 7L), null, null);
            Eq(env["method"], "GET", "the method upper-cased");
            Eq(env["headers"], Map("x-a", "1", "x-b", "0", "x-c", "1.5", "x-d", "100000000000000000000",
                "x-e", "73786976294838210000", "x-f", "1e+21", "x-g", "7", "x-h", "true", "x-i", "0.000001",
                "x-j", "1e-7", "x-k", "-0.0000015", "x-l", "1.5e+300", "x-m", "5e-324", "x-n", "123.456",
                "x-o", Vals("1", "a"), "x-p", "7"), "a header number prints as String() prints it");
        });

        TestCase("attach: the app name is the nearest project's assembly within the repository", () =>
        {
            string top = TempFolder("station-app-");
            Cleanup(() => Remove(top));
            foreach (string folder in new[] { "repo/.git", "repo/a/b/c", "repo/inner", "repo/later",
                "repo/built", "repo/broken", "repo/plain", "repo/cond", "repo/two", "bare/.git", "bare/src",
                "tree/src" })
            {
                Directory.CreateDirectory(Path.Combine(top, folder));
            }
            var files = new Dictionary<string, string>
            {
                ["repo/Outer.csproj"] = "<Project><PropertyGroup><AssemblyName>outer</AssemblyName>"
                    + "</PropertyGroup></Project>",
                ["repo/inner/Inner.csproj"] = "<?xml version=\"1.0\"?>\n<Project Sdk=\"Microsoft.NET.Sdk\">"
                    + "<PropertyGroup><AssemblyName> inner </AssemblyName></PropertyGroup>"
                    + "<PropertyGroup Condition=\"'$(X)' == '1'\"><AssemblyName>conditional</AssemblyName>"
                    + "</PropertyGroup></Project>",
                ["repo/later/Later.csproj"] = "<Project><PropertyGroup><AssemblyName>first</AssemblyName>"
                    + "</PropertyGroup><PropertyGroup><AssemblyName>second</AssemblyName></PropertyGroup></Project>",
                ["repo/built/Built.csproj"] = "<Project><PropertyGroup><AssemblyName>$(Root).App</AssemblyName>"
                    + "</PropertyGroup></Project>",
                ["repo/broken/Broken.csproj"] = "<Project><PropertyGroup>",
                ["repo/plain/Plain.csproj"] = "<!DOCTYPE Project [<!ENTITY e \"entity\">]><Project>"
                    + "<PropertyGroup><AssemblyName>&e;</AssemblyName></PropertyGroup></Project>",
                ["repo/cond/Cond.csproj"] = "<Project><PropertyGroup><AssemblyName Condition=\"true\">c"
                    + "</AssemblyName></PropertyGroup></Project>",
                ["repo/two/A.csproj"] = "<Project><PropertyGroup><AssemblyName>a</AssemblyName></PropertyGroup></Project>",
                ["repo/two/B.csproj"] = "<Project><PropertyGroup><AssemblyName>b</AssemblyName></PropertyGroup></Project>",
                ["tree/.git"] = "gitdir: /elsewhere",
                ["Beyond.csproj"] = "<Project><PropertyGroup><AssemblyName>beyond-the-repository</AssemblyName>"
                    + "</PropertyGroup></Project>",
            };
            foreach (KeyValuePair<string, string> file in files)
            {
                File.WriteAllText(Path.Combine(top, file.Key), file.Value);
            }
            foreach (string[] one in new[]
            {
                new[] { "repo/inner", "Main", "inner" },
                new[] { "repo/a/b/c", "Main", "outer" },
                new[] { "repo/later", "Main", "second" },
                new[] { "repo/built", "Main", "Built" },
                new[] { "repo/broken", "Main", "Broken" },
                new[] { "repo/plain", "Main", "Plain" },
                new[] { "repo/cond", "Main", "Cond" },
                new[] { "repo/two", "Main", "Main" },
                new[] { "bare/src", "Main", "Main" },
                new[] { "tree/src", "Main", "Main" },
                new[] { "bare/src", null, "" },
            })
            {
                Eq(Attach.AppName(Path.Combine(top, one[0]), one[1]), one[2], one[0] + " " + one[1]);
            }
        });
    }

    // The child the exit case runs: it attaches, sends once, and returns
    // without closing.
    // Bound, and kept alive by its stdin alone until the test lets it go.
    private static int HeldChild()
    {
        Station st = AttachStation("require", null, null, null);
        cleanups.Clear();
        BoundAcme(st, new List<Direct>());
        Console.In.ReadToEnd();
        return 0;
    }

    private static int AttachChild()
    {
        Station st = AttachStation("require", null, null, null);
        cleanups.Clear();
        Harness h = BoundAcme(st, new List<Direct>());
        Console.WriteLine(h.Must("http://api.test/x")["status"]);
        return 0;
    }

    private static Dictionary<string, object> ViaProxy()
    {
        return Map("acme", Map("resolve", "proxy"));
    }

    private static string Qp(string text)
    {
        return Uri.EscapeDataString(text);
    }

    private static List<object> Sizes(Station st)
    {
        return HttpEvents(st).Select(ev => HttpOf(ev)["bytes"]).ToList();
    }

    private static byte[] ReadN(Stream stream, int count)
    {
        var buf = new byte[count];
        int got = 0;
        while (got < count)
        {
            int n = stream.Read(buf, got, count - got);
            if (0 == n)
            {
                break;
            }
            got += n;
        }
        return buf.Take(got).ToArray();
    }

    private static Dictionary<string, object> OpeningOf(Attach.Opening opening)
    {
        var out_ = Map("link", opening.Link);
        if (null != opening.Url)
        {
            out_["url"] = opening.Url;
        }
        if (null != opening.Cause)
        {
            out_["cause"] = opening.Cause;
        }
        return out_;
    }

    private sealed class Raw
    {
        public FakeProxy Fake;
        public Station St;
        public Harness H;
        public List<Direct> Direct;
        public Op Op;
    }

    // acme attached and bound, with an operation begun whose body comes raw.
    private static Raw RawSetup(Action<FakeProxy> setup)
    {
        var r = new Raw();
        WithToken(AttachToken);
        r.Fake = Fake(setup);
        r.St = AttachStation(r.Fake.Url, null, null, null);
        Until("attached", 3000, AttachedOf(r.St));
        r.Direct = new List<Direct>();
        r.H = BoundAcme(r.St, r.Direct);
        r.Op = r.H.NewOp();
        r.Op.Raw = true;
        r.H.Begin(r.Op);
        return r;
    }

    /// <summary>A generated C# SDK in miniature: it binds as the station feature does.</summary>
    private sealed class AcmeSdk
    {
        public readonly List<string> Direct = new List<string>();
        public readonly Dictionary<string, object> Options;
        private readonly Station st;
        private readonly string name;

        public AcmeSdk(Dictionary<string, object> options)
        {
            Options = options;
            Dictionary<string, object> fopts =
                FeatureEntryOf(options.GetValueOrDefault("feature"), "station") ?? Map();
            st = Station.From(fopts);
            Dictionary<string, object> binding = st.FeatureBinding(this, new List<string> { "station" }, null,
                AttachSdkConfig("acme"), options, fopts);
            name = (string)binding["plugin"];
        }

        public object Fetch(string fullurl)
        {
            return st.Transport(name, fullurl, Map("method", "GET",
                "headers", Map("authorization", "Bearer " + Options["apikey"])), true, null, (url, def) =>
                {
                    lock (Direct)
                    {
                        Direct.Add(url);
                    }
                    return Map("status", 200, "headers", Map(), "body", "direct");
                });
        }
    }
}

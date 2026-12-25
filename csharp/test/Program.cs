// RUN: make test
// RUN-SOME: ./test/bin/Debug/net8.0/stationtest secretname
//
// The station conformance suite: the pure-contract half of the design's
// (13) corpus, from spec/station.json, through voxgig/omni - the same
// file every port runs. Sections that need live SDK machinery (event
// correlation) live in the consumer end-to-end suites against real
// generated SDKs; the corpus carries what a port can prove with no SDK
// present. The focused unit cases below cover the station mechanics the
// corpus cannot reach without an SDK: the event ring, the broker's
// miss-vs-error and floor-less scrub, the binding guards, and the events
// and scrub around the transport middleware's copy-on-inject.
//
// No third-party test framework: a failing omni check throws OmniError,
// so `make test` stays dependency-free (the sekreto/omni pattern).

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;

using Voxgig.Omni;
using Voxgig.Sekreto;
using Voxgig.Station;

internal static partial class Program
{
    private static string only;
    private static int passcount;
    private static int failcount;

    // Find the shared spec directory by walking up from the working dir.
    private static string SpecFile(string name)
    {
        var dir = new DirectoryInfo(Directory.GetCurrentDirectory());

        for (int step = 0; step < 8 && null != dir; step++)
        {
            string cand = Path.Combine(dir.FullName, "spec", name);
            if (File.Exists(cand))
            {
                return cand;
            }
            dir = dir.Parent;
        }

        throw new OmniError("station: spec not found: " + name);
    }

    // --- corpus subjects ---

    private static readonly Subject SECRETNAME = args =>
    {
        var vin = (IDictionary<string, object>)Denull(args[0]);
        string slug = Convert.ToString(At(vin, "slug"));
        object index = At(vin, "index");
        string secretname = Descriptor.SecretnameOf(slug,
            index is long || index is int || index is double ? (int)Convert.ToDouble(index) : 0,
            At(vin, "secret"), At(vin, "option"));
        return new Dictionary<string, object>
        {
            ["envtoken"] = Descriptor.EnvToken(slug),
            ["secretname"] = secretname,
            ["envkey"] = Names.EnvKey(secretname),
        };
    };

    private static readonly Subject PLACEHOLDER = args =>
        SecretBroker.PlaceholderFor(Convert.ToString(args[0]));

    private static readonly Subject SUBSTITUTE = args =>
    {
        SecretBroker.Substituted sent = SecretBroker.Substitute(
            Convert.ToString(Descriptor.GetProp(args[0], "url")),
            Descriptor.AsMap(Descriptor.GetProp(args[0], "headers")),
            Convert.ToString(Descriptor.GetProp(args[0], "placeholder")),
            Convert.ToString(Descriptor.GetProp(args[0], "value")));
        return new Dictionary<string, object>
        {
            ["url"] = sent.Url,
            ["headers"] = sent.Headers,
        };
    };

    private static readonly Subject CONSTRUCT = args =>
    {
        var vin = (IDictionary<string, object>)Denull(args[0]);
        return Construct.Of(vin, SecretBroker.PlaceholderFor(TextAt(vin, "plugin")));
    };

    private static readonly Subject FILL = args =>
    {
        var vin = (IDictionary<string, object>)Denull(args[0]);
        SecretBroker.Filled out_ = SecretBroker.Fill(Construct.Place.Of(At(vin, "place")),
            TextAt(vin, "placeholder"), TextAt(vin, "url"), At(vin, "defurl") as string,
            MapAt(vin, "headers"));
        var sent = Map("url", out_.Url, "headers", out_.Headers);
        if (null != out_.Defurl)
        {
            sent["defurl"] = out_.Defurl;
        }
        return sent;
    };

    private static readonly Subject ALLOW = args =>
    {
        var vin = (IDictionary<string, object>)Denull(args[0]);
        return Allow.AllowCheck(At(vin, "allow"), Allow.OpRef.Of(At(vin, "op")),
            At(vin, "method") as string);
    };

    private static readonly Subject DESCRIPTOR = args =>
        Voxgig.Station.Descriptor.NormalizeDescriptor(
            Denull(Descriptor.GetProp(args[0], "config")),
            Descriptor.GetProp(args[0], "feature")).Descriptor;

    private static readonly Subject DESCWARN = args =>
        Voxgig.Station.Descriptor.NormalizeDescriptor(
            Denull(Descriptor.GetProp(args[0], "config")),
            Descriptor.GetProp(args[0], "feature")).Warnings.Count;

    // Spec nulls arrive as omni's NULLMARK sentinel; restore them so the
    // serializer sees what the spec means.
    private static object Denull(object val)
    {
        if (Runner.NULLMARK.Equals(val))
        {
            return null;
        }
        if (val is IList<object> list)
        {
            var out_ = new List<object>();
            foreach (object entry in list)
            {
                out_.Add(Denull(entry));
            }
            return out_;
        }
        if (val is IDictionary<string, object> map)
        {
            var out_ = new Dictionary<string, object>();
            foreach (KeyValuePair<string, object> entry in map)
            {
                out_[entry.Key] = Denull(entry.Value);
            }
            return out_;
        }
        return val;
    }

    private static readonly Subject CANONICAL = args =>
        Descriptor.CanonicalSerialize(Denull(args[0]));

    // A `ref` asks for the options that named instance is constructed with.
    private static readonly Subject INSTANCE = args =>
    {
        Dictionary<string, object> profile = Profile.ResolveProfile(
            Denull(Descriptor.GetProp(args[0], "config")),
            Convert.ToString(Descriptor.GetProp(args[0], "profile")));
        if (!(Descriptor.GetProp(args[0], "ref") is string ref_))
        {
            return profile;
        }
        return Profile.InstanceOptions(
            Profile.BlockOf(profile, ref_), Denull(Descriptor.GetProp(args[0], "opts")));
    };

    private static readonly Subject INSTANCEREF = args =>
        Station.InstanceRef(Convert.ToString(Descriptor.GetProp(args[0], "api")),
            Descriptor.GetProp(args[0], "opts"));

    private static readonly Subject ERRORS = args => StationError.IsKnownCode(args[0]);

    private static readonly Subject EVENT = args =>
        EventsOf((IDictionary<string, object>)Denull(args[0]));

    private static readonly Subject INJECT = args =>
        InjectOf((IDictionary<string, object>)Denull(args[0]));

    private static readonly Subject ORDER = args =>
        OrderOf((IDictionary<string, object>)Denull(args[0]));

    private static readonly Subject SCRUB = args =>
        ScrubOf((IDictionary<string, object>)Denull(args[0]));

    private static readonly Subject SOLO = args =>
        SoloOf((IDictionary<string, object>)Denull(args[0]));

    // A fake SDK holding the options given, the credentials given held at
    // their positions, then one request: what reached the wire, and what the
    // SDK's own fetchdef and options still hold. The generated wrap passes
    // the client's mode as `live`.
    private static Dictionary<string, object> InjectOf(IDictionary<string, object> vin)
    {
        Station st = MemoryStation(Map(), null);
        string plugin = TextAt(vin, "plugin");
        var config = new Dictionary<string, object>(MapAt(vin, "config"));
        config["main"] = Map("name", plugin, "slug", plugin, "version", "0.0.1", "target", "csharp");
        config["entity"] = Map();
        var options = (Dictionary<string, object>)MapAt(vin, "options");
        List<string> held = TextsOf(At(vin, "held"));
        for (int i = 0; i < held.Count; i++)
        {
            st.Hoist(plugin, held[i], i);
        }
        st.FeatureBinding(new object(), new List<string> { "station" }, null, config, options, Map());

        var fetchdef = (Dictionary<string, object>)MapAt(vin, "fetchdef");
        var sent = new Dictionary<string, object>();
        st.Transport(plugin, TextAt(vin, "url"), fetchdef, "live" == TextAt(vin, "mode"), null,
            (url, def) =>
            {
                sent["url"] = url;
                sent["defurl"] = def.GetValueOrDefault("url");
                sent["headers"] = new Dictionary<string, object>(
                    Descriptor.AsMap(def.GetValueOrDefault("headers")));
                return Map("status", 200);
            });
        st.Close();
        return Map("sent", sent, "kept", Map("headers", fetchdef.GetValueOrDefault("headers"),
            "options", options, "url", fetchdef.GetValueOrDefault("url")));
    }

    // Held values over a text, or one request through a fake SDK's transport
    // with its credential resident or kept in its own options, which fails
    // quoting a header where one is named: the failure as the SDK sees it,
    // and the http and error events station recorded.
    private static object ScrubOf(IDictionary<string, object> vin)
    {
        Station st = MemoryStation(Map(), null);
        if (vin.ContainsKey("text"))
        {
            List<string> held = TextsOf(At(vin, "held"));
            for (int i = 0; i < held.Count; i++)
            {
                BindResident(st, "held" + i, held[i]);
            }
            string text = st.Redact(TextAt(vin, "text"));
            st.Close();
            return text;
        }

        string plugin = TextAt(vin, "plugin");
        var answer = MapAt(vin, "answer");
        if (vin.ContainsKey("apikey"))
        {
            BindResident(st, plugin, TextAt(vin, "apikey"));
        }
        else
        {
            BindOwn(st, plugin, MapAt(vin, "config"), MapAt(vin, "options"));
        }
        string err = null;
        try
        {
            st.Transport(plugin, TextAt(vin, "url"), (Dictionary<string, object>)MapAt(vin, "fetchdef"),
                true, null, (url, def) =>
                {
                    if (true.Equals(At(answer, "fail")))
                    {
                        string quote = TextAt(answer, "quote");
                        throw new Exception("failed: GET " + url + " (" + def.GetValueOrDefault("url") + ")"
                            + ("" == quote ? ""
                                : " " + quote + ": "
                                    + Descriptor.AsMap(def.GetValueOrDefault("headers")).GetValueOrDefault(quote)));
                    }
                    string body = TextAt(answer, "body");
                    return Map("status", NumAt(answer, "status"), "body", body, "headers",
                        Map("content-length", System.Text.Encoding.UTF8.GetByteCount(body).ToString()));
                });
        }
        catch (Exception failure)
        {
            err = failure.Message;
        }

        string every = System.Text.Json.JsonSerializer.Serialize(st.Events(),
            new System.Text.Json.JsonSerializerOptions
            {
                Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
            });
        var events = new List<object>();
        foreach (var ev in st.Events())
        {
            object kind = ev.GetValueOrDefault("kind");
            if ("http".Equals(kind))
            {
                events.Add(Map("kind", "http", "status",
                    Descriptor.AsMap(ev["http"]).GetValueOrDefault("status")));
            }
            else if ("error".Equals(kind))
            {
                events.Add(Map("kind", "error", "message",
                    Descriptor.AsMap(ev["err"]).GetValueOrDefault("message")));
            }
        }
        var shown = Map("events", events, "clean", every == st.Redact(every));
        if (null != err)
        {
            shown["err"] = err;
        }
        st.Close();
        return shown;
    }

    // One request through a fake SDK's transport with no proxy to reach:
    // refused, with its error event, or sent, with its http event.
    private static object SoloOf(IDictionary<string, object> vin)
    {
        string plugin = TextAt(vin, "plugin");
        var sdk = Map();
        if (vin.ContainsKey("block"))
        {
            sdk[plugin] = MapAt(vin, "block");
        }
        var st = new Station(Map("proxy", TextAt(vin, "proxy"),
            "config", Map("station", 1, "profiles", Map("default", Map("sdk", sdk)))));
        var options = st.Options(Map());
        var config = SdkConfig(plugin, plugin);
        var sdkOptions = Descriptor.AsMap(config["options"]);
        if (FlagAt(vin, "auth"))
        {
            sdkOptions["auth"] = Map("prefix", "Bearer");
        }
        else
        {
            sdkOptions.Remove("auth");
        }
        st.FeatureBinding(new object(), new List<string> { "station" }, null, config, options,
            Descriptor.AsMap(Descriptor.GetProp(options.GetValueOrDefault("feature"), "station")));

        int sent = 0;
        string err = null;
        try
        {
            st.Transport(plugin, TextAt(vin, "url"), Map("method", "GET", "headers", Map()),
                "live" == TextAt(vin, "mode"), null, false, Allow.OpRef.Of(At(vin, "op")), (url, def) =>
                {
                    sent++;
                    return Map("status", 200, "body", "", "headers", Map("content-length", "0"));
                });
        }
        catch (Exception failure)
        {
            err = failure.Message;
        }

        var events = new List<object>();
        foreach (var ev in st.Events())
        {
            object kind = ev.GetValueOrDefault("kind");
            if ("http".Equals(kind))
            {
                events.Add(Map("kind", "http", "status",
                    Descriptor.AsMap(ev["http"]).GetValueOrDefault("status")));
            }
            else if ("error".Equals(kind))
            {
                var e = Descriptor.AsMap(ev["err"]);
                events.Add(Map("kind", "error", "code", e.GetValueOrDefault("code"),
                    "message", e.GetValueOrDefault("message")));
            }
        }
        var shown = Map("sent", sent, "events", events);
        if (null != err)
        {
            shown["err"] = err;
        }
        st.Close();
        return shown;
    }

    // A key the caller passed to construction, which registration hoists.
    private static void BindResident(Station st, string name, string apikey)
    {
        var options = st.Options(Map("apikey", apikey));
        var config = SdkConfig(name, name);
        Descriptor.AsMap(config["options"])["auth"] = Map("prefix", "Bearer");
        st.FeatureBinding(new object(), new List<string> { "station" }, null, config, options,
            Descriptor.AsMap(Descriptor.GetProp(options.GetValueOrDefault("feature"), "station")));
    }

    // One instance of a fake SDK constructed without station: its config's
    // options, needs and schemes as given, else auth with the prefix Bearer,
    // and the credential its own options keep.
    private static void BindOwn(Station st, string name, IDictionary<string, object> given,
        IDictionary<string, object> options)
    {
        var config = Map("options", Map("server", Map(), "auth", Map("prefix", "Bearer")));
        foreach (var entry in given ?? new Dictionary<string, object>())
        {
            config[entry.Key] = entry.Value;
        }
        config["main"] = Map("name", name, "slug", name, "version", "0.0.1", "target", "csharp");
        config["entity"] = Map();
        st.FeatureBinding(new object(), new List<string> { "station" }, null, config,
            null == options ? Map() : (Dictionary<string, object>)options, Map());
    }

    // One instance of a fake SDK, solo: one request through its transport, or
    // one operation through its hooks, as the generated feature calls them. The
    // events of that kind, less clock and corr.
    private static List<object> EventsOf(IDictionary<string, object> vin)
    {
        Station st = MemoryStation(Map(), null);
        string plugin = TextAt(vin, "plugin");
        var options = st.Options(Map());
        st.FeatureBinding(new object(), new List<string> { "station" }, null,
            SdkConfig(plugin, plugin), options,
            Descriptor.AsMap(Descriptor.GetProp(options.GetValueOrDefault("feature"), "station")));

        string kind = vin.ContainsKey("http") ? "http" : "op";
        if ("http" == kind)
        {
            var http = MapAt(vin, "http");
            st.Transport(plugin, TextAt(http, "url"), Map("method", TextAt(http, "method")),
                false, null, (url, def) => Map("status", 200));
        }
        else
        {
            var op = MapAt(vin, "op");
            string corr = null;
            long? start = null;
            foreach (string stage in TextsOf(At(op, "stages")))
            {
                string[] hook = stage.Split(':');
                if ("PrePoint" == hook[0])
                {
                    corr = st.NextCorr();
                    start = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                }
                else
                {
                    st.OpEvent(plugin, corr, start, TextAt(op, "entity"), TextAt(op, "name"),
                        "PreDone" == hook[0] ? hook[1] : "unexpected");
                }
            }
        }

        string[] keys = "http" == kind
            ? new[] { "method", "host", "path", "status" }
            : new[] { "entity", "op", "outcome" };
        var shown = new List<object>();
        foreach (var ev in st.Events())
        {
            if (!kind.Equals(ev.GetValueOrDefault("kind")))
            {
                continue;
            }
            var body = Descriptor.AsMap(ev[kind]);
            var part = new Dictionary<string, object>();
            foreach (string key in keys)
            {
                part[key] = body.GetValueOrDefault(key);
            }
            shown.Add(Map("kind", kind, "plugin", ev.GetValueOrDefault("plugin"),
                "api", ev.GetValueOrDefault("api"), kind, part));
        }
        st.Close();
        return shown;
    }

    // A fake SDK whose features init in the order given, each wrapping the
    // transport the one before it left, then each request as one operation,
    // as the generated feature calls them: what reached the wire, and the
    // http and op events station saw.
    private static Dictionary<string, object> OrderOf(IDictionary<string, object> vin)
    {
        Station st = MemoryStation(Map(), null);
        string plugin = TextAt(vin, "plugin");
        List<string> names = TextsOf(At(vin, "features"));
        var options = st.Options(Map());
        var config = SdkConfig(plugin, plugin);
        Descriptor.AsMap(config["options"]).Remove("auth");
        try
        {
            st.FeatureBinding(new object(), names, null, config, options,
                Descriptor.AsMap(Descriptor.GetProp(options.GetValueOrDefault("feature"), "station")));
        }
        catch
        {
            st.Close();
            throw;
        }

        var statuses = At(vin, "statuses") as IList<object> ?? new List<object>();
        bool live = !names.Contains("test");
        int sent = 0;
        string corr = null;
        Station.TransportFunc transport = (url, def) =>
        {
            int status = sent < statuses.Count ? (int)Convert.ToDouble(statuses[sent]) : 200;
            sent++;
            return Map("status", status);
        };
        foreach (string name in names)
        {
            Station.TransportFunc inner = transport;
            if ("test" == name)
            {
                transport = (url, def) => Map("status", 200);
            }
            else if ("station" == name)
            {
                transport = (url, def) => st.Transport(plugin, url, def, live, corr, inner);
            }
            else if ("retry" == name)
            {
                transport = (url, def) =>
                {
                    object res = inner(url, def);
                    for (int k = 0; k < 2 && 503 == StatusOf(res); k++)
                    {
                        res = inner(url, def);
                    }
                    return res;
                };
            }
            else if ("cache" == name)
            {
                var memo = new Dictionary<string, object>();
                transport = (url, def) =>
                {
                    if (!memo.TryGetValue(url, out object res))
                    {
                        res = inner(url, def);
                        memo[url] = res;
                    }
                    return res;
                };
            }
        }

        for (int r = 0; r < NumAt(vin, "requests"); r++)
        {
            corr = st.NextCorr();
            long start = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            object res = transport("https://api.example.com/v1/notes", Map("method", "GET"));
            st.OpEvent(plugin, corr, start, "note", "list", 400 > StatusOf(res) ? "ok" : "err");
        }

        var events = new List<object>();
        foreach (var ev in st.Events())
        {
            object kind = ev.GetValueOrDefault("kind");
            if ("http".Equals(kind))
            {
                events.Add(Map("kind", "http", "status", Descriptor.GetProp(ev["http"], "status")));
            }
            else if ("op".Equals(kind))
            {
                events.Add(Map("kind", "op", "outcome", Descriptor.GetProp(ev["op"], "outcome")));
            }
        }
        st.Close();
        return Map("sent", sent, "events", events);
    }

    private static int StatusOf(object res)
    {
        return (int)Convert.ToDouble(Descriptor.GetProp(res, "status") ?? 0);
    }

    private static readonly Subject CONFIG = args =>
        Shape.ValidateConfig(Shape.NormalizeConfig(args[0] is string text
            ? Profile.ParseConfig(text)
            : Denull(args[0])));

    private static readonly Subject FEATURE = args =>
    {
        object vin = args[0];
        if (null != Descriptor.GetProp(vin, "check"))
        {
            var faults = new List<object>();
            foreach (Feature.Fault f in Feature.CheckFeatures(
                Descriptor.AsMap(Denull(Descriptor.GetProp(vin, "check"))),
                Map("features", Denull(Descriptor.GetProp(vin, "features")))))
            {
                var fault = Map("code", f.Code, "feature", f.Feature);
                if (null != f.Key)
                {
                    fault["key"] = f.Key;
                }
                if (true.Equals(Descriptor.GetProp(vin, "message")))
                {
                    fault["message"] = f.Message;
                }
                faults.Add(fault);
            }
            return faults;
        }
        if (null != Descriptor.GetProp(vin, "merged"))
        {
            List<Feature.Ordered> ordered = Feature.ResolveOrder(
                Descriptor.AsMap(Denull(Descriptor.GetProp(vin, "merged"))));
            Feature.CheckPin(ordered);
            return ordered.ConvertAll(o => (object)o.Name);
        }
        return Feature.MergeFeatures(Feature.FeatureSources(
            Denull(Descriptor.GetProp(vin, "base")),
            Denull(Descriptor.GetProp(vin, "overlay")),
            Convert.ToString(Descriptor.GetProp(vin, "api")),
            Convert.ToString(Descriptor.GetProp(vin, "ref"))));
    };

    // The wire's pure half (station-attach.md): one driver per section, each
    // entry naming the decision it runs by its one key.
    private static readonly Subject DEGRADE = args => Degrade(Descriptor.AsMap(Denull(args[0])));

    private static readonly Subject ENVELOPE = args => Envelope(Descriptor.AsMap(Denull(args[0])));

    private static readonly Subject REDACT = args =>
    {
        Dictionary<string, object> vin = Descriptor.AsMap(Denull(args[0]));
        Attach.Placement put = Attach.Placed(TextAt(vin, "rung"), TextAt(vin, "url"),
            MapAt(vin, "headers"), TextAt(vin, "placeholder"), TextAt(vin, "value"),
            vin.GetValueOrDefault("carries"));
        if (null != put.Gap)
        {
            return Map("gap", put.Gap);
        }
        var out_ = Map("headers", put.Headers, "redact", put.Redact.ConvertAll(n => (object)n));
        if (null != put.Credential)
        {
            out_["credential"] = put.Credential;
        }
        return out_;
    };

    private static object At(IDictionary<string, object> node, string key)
    {
        return null != node && node.TryGetValue(key, out object val) ? val : null;
    }

    private static string TextAt(IDictionary<string, object> node, string key)
    {
        return null != node && node.TryGetValue(key, out object val) && val is string text ? text : "";
    }

    private static int NumAt(IDictionary<string, object> node, string key)
    {
        return null != node && node.TryGetValue(key, out object val)
            && (val is long || val is int || val is double)
            ? (int)Convert.ToDouble(val) : 0;
    }

    private static bool FlagAt(IDictionary<string, object> node, string key)
    {
        return null != node && node.TryGetValue(key, out object val) && val is bool flag && flag;
    }

    private static IDictionary<string, object> MapAt(IDictionary<string, object> node, string key)
    {
        return null != node && node.TryGetValue(key, out object val)
            ? val as IDictionary<string, object> : null;
    }

    private static List<string> TextsOf(object val)
    {
        var out_ = new List<string>();
        if (val is IList<object> items)
        {
            foreach (object item in items)
            {
                out_.Add(item as string ?? "");
            }
        }
        return out_;
    }

    private static Dictionary<string, object> ObjectMap(IDictionary<string, string> texts)
    {
        var out_ = new Dictionary<string, object>();
        foreach (KeyValuePair<string, string> entry in texts)
        {
            out_[entry.Key] = entry.Value;
        }
        return out_;
    }

    private static Dictionary<string, object> DecisionOf(Attach.Decision next)
    {
        var out_ = new Dictionary<string, object>();
        if (null != next.Then)
        {
            out_["then"] = next.Then;
        }
        if (null != next.Raise)
        {
            out_["raise"] = next.Raise;
        }
        if (next.Warn)
        {
            out_["warn"] = true;
        }
        if (next.Detach)
        {
            out_["detach"] = true;
        }
        return out_;
    }

    private static object Degrade(Dictionary<string, object> entry)
    {
        if (entry.ContainsKey("open"))
        {
            IDictionary<string, object> vin = MapAt(entry, "open");
            Attach.Opening opened = Attach.OpeningFor(TextAt(vin, "proxy"), TextAt(vin, "env"),
                FlagAt(vin, "token"));
            var out_ = Map("link", opened.Link);
            if ("off" != opened.Link)
            {
                out_["url"] = opened.Url;
            }
            if ("solo" == opened.Link)
            {
                out_["cause"] = opened.Cause;
            }
            return out_;
        }
        if (entry.ContainsKey("probe"))
        {
            IDictionary<string, object> vin = MapAt(entry, "probe");
            Attach.ProbeCall call = Attach.ProbeRequest(TextAt(vin, "token"), TextAt(vin, "nonce"));
            return Map("method", call.Method, "path", call.Path, "headers", ObjectMap(call.Headers));
        }
        if (entry.ContainsKey("handshake"))
        {
            IDictionary<string, object> vin = MapAt(entry, "handshake");
            IDictionary<string, object> got = MapAt(vin, "health");
            Attach.Health health = null == got ? null : new Attach.Health(NumAt(got, "status"),
                got.TryGetValue("proof", out object proof) ? proof as string : null,
                TextAt(got, "body"));
            Attach.Verdict judged = Attach.VerdictOf(TextAt(vin, "token"), TextAt(vin, "nonce"),
                health);
            var out_ = Map("link", judged.Link);
            if ("solo" == judged.Link)
            {
                out_["cause"] = judged.Cause;
            }
            return out_;
        }
        if (entry.ContainsKey("route"))
        {
            IDictionary<string, object> vin = MapAt(entry, "route");
            return DecisionOf(Attach.Route(TextAt(vin, "proxy"), TextAt(vin, "link"),
                TextAt(vin, "rung"), FlagAt(vin, "live")));
        }
        if (entry.ContainsKey("aside"))
        {
            IDictionary<string, object> vin = MapAt(entry, "aside");
            return DecisionOf(Attach.Aside(TextAt(vin, "proxy"), TextAt(vin, "rung")));
        }
        if (entry.ContainsKey("after"))
        {
            IDictionary<string, object> vin = MapAt(entry, "after");
            IDictionary<string, object> lost = MapAt(vin, "lost");
            Attach.Outcome outcome = null == lost
                ? Attach.Outcome.RefusedWith(TextAt(vin, "refused"))
                : Attach.Outcome.LostWith(FlagAt(lost, "delivered"));
            return DecisionOf(Attach.After(TextAt(vin, "proxy"), TextAt(vin, "rung"),
                NumAt(vin, "attempt"), outcome));
        }
        if (entry.ContainsKey("reprobe"))
        {
            IDictionary<string, object> vin = MapAt(entry, "reprobe");
            return Attach.Reprobes(TextAt(vin, "proxy"), FlagAt(vin, "ever"));
        }
        var waits = new List<object>();
        for (int wait = Attach.BackoffMin; waits.Count < NumAt(entry, "backoff");
            wait = Attach.NextBackoff(wait))
        {
            waits.Add(wait);
        }
        return waits;
    }

    private static object Envelope(Dictionary<string, object> entry)
    {
        if (entry.ContainsKey("answer"))
        {
            IDictionary<string, object> vin = MapAt(entry, "answer");
            var flat = new List<string>();
            if (vin.TryGetValue("headers", out object pairs) && pairs is IList<object> list)
            {
                foreach (object pair in list)
                {
                    flat.AddRange(TextsOf(pair));
                }
            }
            byte[] body = vin.TryGetValue("body", out object text) && text is string str
                ? System.Text.Encoding.UTF8.GetBytes(str) : null;
            Attach.Answer answer = Attach.AnswerOf(flat, body);
            if ("response" == answer.Kind)
            {
                var headers = new List<object>();
                foreach (string[] pair in answer.Headers)
                {
                    headers.Add(new List<object>(pair));
                }
                return Map("response",
                    Map("status", answer.Status, "headers", headers, "empty", answer.Empty));
            }
            if ("refused" == answer.Kind)
            {
                return Map("refused", answer.Code, "message", answer.Message);
            }
            return Map("lost", Map("delivered", true));
        }

        IDictionary<string, object> req = MapAt(entry, "request");
        object sentBody = At(req, "body");
        if (sentBody is IDictionary<string, object> coded && At(coded, "hex") is string hex)
        {
            sentBody = Convert.FromHexString(hex);
        }
        Dictionary<string, object> sent = Attach.EnvelopeOf(TextAt(req, "url"), TextAt(req, "method"),
            MapAt(req, "headers"), sentBody, At(req, "carries"));
        if (null == sent)
        {
            return Map("gap", "body");
        }
        Dictionary<string, string> forward = Attach.ForwardHeaders(TextAt(req, "session"),
            TextAt(req, "instance"), TextAt(req, "corr"), At(req, "grant") as string,
            TextsOf(At(req, "redact")), At(req, "credential") as string);
        return Map("headers", ObjectMap(Attach.WireHeaders(TextAt(req, "token"), "/v1/forward", forward)),
            "envelope", sent);
    }

    private sealed class Driver
    {
        public readonly string Name;
        public readonly Subject Subject;

        public Driver(string name, Subject subject)
        {
            Name = name;
            Subject = subject;
        }
    }

    // One driver per section this port RUNS; the per-section tests are
    // registered from this table, and `sections-covered` holds it, with the
    // pending pins, to exactly the corpus's sections.
    private static readonly Driver[] DRIVERS =
    {
        new Driver("secretname", SECRETNAME),
        new Driver("placeholder", PLACEHOLDER),
        new Driver("substitute", SUBSTITUTE),
        new Driver("construct", CONSTRUCT),
        new Driver("fill", FILL),
        new Driver("allow", ALLOW),
        new Driver("descriptor", DESCRIPTOR),
        new Driver("descriptorwarnings", DESCWARN),
        new Driver("canonical", CANONICAL),
        new Driver("config", CONFIG),
        new Driver("instance", INSTANCE),
        new Driver("instanceref", INSTANCEREF),
        new Driver("feature", FEATURE),
        new Driver("errors", ERRORS),
        new Driver("event", EVENT),
        new Driver("inject", INJECT),
        new Driver("order", ORDER),
        new Driver("scrub", SCRUB),
        new Driver("solo", SOLO),
        new Driver("degrade", DEGRADE),
        new Driver("envelope", ENVELOPE),
        new Driver("redact", REDACT),
    };

    // The sections this port does not run, each with its reason.
    private static readonly string[][] PENDING = { };

    // --- harness ---

    private static void TestCase(string name, Action body)
    {
        if (!Selected(name))
        {
            return;
        }

        try
        {
            body();
            passcount++;
            Console.WriteLine("ok   - " + name);
        }
        catch (SkipCase skip)
        {
            skipcount++;
            Console.WriteLine("skip - " + name + ": " + skip.Message);
        }
        catch (Exception err)
        {
            failcount++;
            Console.WriteLine("FAIL - " + name);
            Console.WriteLine(err.Message.StartsWith("station: check failed", StringComparison.Ordinal)
                ? err.Message : err.ToString());
        }
        finally
        {
            EndCase();
        }
    }

    // A trailing * selects every case whose name starts with what precedes it.
    private static bool Selected(string name)
    {
        return null == only || name == only
            || (only.EndsWith("*", StringComparison.Ordinal)
                && name.StartsWith(only.Substring(0, only.Length - 1), StringComparison.Ordinal));
    }

    private static void Check(bool cond, string what)
    {
        if (!cond)
        {
            throw new InvalidOperationException("station: check failed: " + what);
        }
    }

    private static Dictionary<string, object> Map(params object[] pairs)
    {
        var out_ = new Dictionary<string, object>();
        for (int index = 0; index + 1 < pairs.Length; index += 2)
        {
            out_[Convert.ToString(pairs[index])] = pairs[index + 1];
        }
        return out_;
    }

    private static List<object> Vals(params object[] items)
    {
        return new List<object>(items);
    }

    // A station over a memory provider chain, isolated from the ambient
    // instance and from any station.json on disk.
    private static Station MemoryStation(Dictionary<string, object> values,
        Dictionary<string, object> plugin)
    {
        var profile = Map(
            "secrets", Map("providers", Vals(Map("kind", "memory", "values", values))));
        if (null != plugin)
        {
            profile["sdk"] = plugin;
        }
        var config = Map("station", 1, "profiles", Map("default", profile));
        return new Station(Map("config", config));
    }

    // A broker over the chain as a station resolves it.
    private static SecretBroker ChainBroker(params object[] providers)
    {
        return new SecretBroker(Profile.ResolveProfile(Map("station", 1, "profiles",
            Map("default", Map("secrets", Map("providers", Vals(providers))))), "default")["providers"]);
    }

    // The embedded-config shape a generated SDK carries, small.
    private static Dictionary<string, object> SdkConfig(string name, string slug)
    {
        var main = Map("name", name);
        if (null != slug)
        {
            main["slug"] = slug;
            main["version"] = "0.0.1";
            main["target"] = "csharp";
        }
        return Map(
            "main", main,
            "feature", Map("test", Map()),
            "options", Map(
                "base", "http://localhost:8000",
                "auth", Map("prefix", ""),
                "entity", Map("todo", Map())),
            "entity", Map("todo", Map(
                "name", "todo",
                "fields", Vals(Map("name", "title", "kind", "String")),
                "op", Map("list", Map("points", Vals(Map(
                    "method", "GET",
                    "orig", "/api/todo",
                    "parts", Vals("api", "todo"))))))));
    }

    // A Basic SDK's embedded config, as sdkgen 5.0.0 writes it.
    private static Dictionary<string, object> BasicConfig()
    {
        return Map(
            "main", Map("name", "lob", "slug", "lob", "version", "0.0.1", "target", "csharp"),
            "needs", Vals("username", "password"),
            "options", Map("auth", Map("prefix", "Basic"), "server", Map()),
            "schemes", Vals(Map("kind", "basic", "name", "BasicAuth",
                "needs", Vals("username", "password"), "auth", Map("prefix", "Basic"))),
            "entity", Map());
    }

    // A Basic instance bound under its profile's `secret` and the station
    // option given: the first name Plugins() reports, and the credential its
    // live request carried, decoded.
    private static string BasicSent(object secret, object option)
    {
        Station st = MemoryStation(Map("LOB_USER", "alice", "LOB_PASS", "open sesame",
            "LOB_ADMIN", "root", "LOB_SECRET", "derived"), Map("lob", Map("secret", secret)));
        var fopts = Map("instance", "lob");
        if (null != option)
        {
            fopts["secret"] = option;
        }
        st.FeatureBinding(new object(), new List<string> { "station" }, null, BasicConfig(), Map(), fopts);
        const string url = "https://api.example.com/v1/notes";
        object authorization = null;
        st.Transport("lob", url, Map("method", "GET", "url", url, "headers", Map()), true, null,
            (sendurl, def) =>
            {
                authorization = Descriptor.GetProp(def["headers"], "authorization");
                return Map("status", 200);
            });
        object first = st.Plugins()[0].GetValueOrDefault("secretname");
        st.Close();
        string basic = Convert.ToString(authorization).Substring("Basic ".Length);
        return first + " " + System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(basic));
    }

    private static Dictionary<string, object> Bind(Station st, object client,
        Dictionary<string, object> options)
    {
        var fopts = Descriptor.AsMap(Descriptor.GetProp(
            options.GetValueOrDefault("feature"), "station"));
        return st.FeatureBinding(client, new List<string> { "station" }, null,
            SdkConfig("TestPlug", "test-plug"), options, fopts);
    }

    // The warnings of one instance, or of every instance.
    private static List<string> WarningsOf(Station st, string plugin)
    {
        var out_ = new List<string>();
        foreach (var ev in st.Events())
        {
            if (Descriptor.GetProp(ev.GetValueOrDefault("meta"), "warn") is string warn
                && (null == plugin || plugin.Equals(ev.GetValueOrDefault("plugin"))))
            {
                out_.Add(warn);
            }
        }
        return out_;
    }

    private static bool Unchanged(Dictionary<string, object> before, Dictionary<string, object> after)
    {
        return before.Count == after.Count && after.All(kv =>
            before.TryGetValue(kv.Key, out object was) && ReferenceEquals(was, kv.Value));
    }

    private static bool ReachesStation(object value)
    {
        if (value is Station)
        {
            return true;
        }
        if (value is IDictionary<string, object> map)
        {
            return map.Values.Any(ReachesStation);
        }
        return value is IList<object> list && list.Any(ReachesStation);
    }

    private static string EventText(Station st)
    {
        return string.Join("\n", st.Events().ConvertAll(ev => Descriptor.CanonicalSerialize(ev)));
    }

    private static int Main(string[] args)
    {
        if (0 < args.Length && "--attach-child" == args[0])
        {
            return AttachChild();
        }
        if (0 < args.Length && "--held-child" == args[0])
        {
            return HeldChild();
        }
        if (0 < args.Length)
        {
            only = args[0];
        }

        // No case reads the token or station.json of whoever runs the suite.
        suiteHome = TempFolder("station-suite-");
        EndCase();

        RunPack R = Runner.MakeRunner(SpecFile("station.json")).Run("station");

        // The shared corpus (design 13), registered from the table.
        foreach (Driver driver in DRIVERS)
        {
            TestCase(driver.Name, () =>
            {
                object set = R.Set(driver.Name);
                Check(null != set, "corpus section missing: " + driver.Name);
                R.RunSet(set, driver.Subject);
            });
        }

        // The guard reads the corpus file itself: the runner resolves a
        // named section, so it cannot see one nobody named.
        TestCase("sections-covered", () =>
        {
            var spec = Json.Parse(File.ReadAllText(SpecFile("station.json")));
            var present = new List<string>(Descriptor.AsMap(Descriptor.GetProp(
                Descriptor.GetProp(spec, "primary"), "station")).Keys);
            Check(0 < present.Count, "spec has primary.station sections");
            present.Sort(StringComparer.Ordinal);

            var covered = new SortedSet<string>(StringComparer.Ordinal);
            foreach (Driver driver in DRIVERS)
            {
                Check(covered.Add(driver.Name), "one driver per section: " + driver.Name);
            }
            foreach (string[] pending in PENDING)
            {
                Check(covered.Add(pending[0]), "a pending section has no driver: " + pending[0]);
            }
            Check(string.Join(", ", present) == string.Join(", ", covered),
                "corpus sections [" + string.Join(", ", present) + "] are covered by ["
                + string.Join(", ", covered) + "]");
        });

        // Focused unit cases: the mechanics the corpus cannot reach.

        // The corpus runs these through ParseConfig; the refusal LoadConfig
        // raises names the file, which no corpus entry can.
        TestCase("config: an unpaired surrogate escape is refused", () =>
        {
            foreach (string literal in new[] {
                "\"joplin$a\\ud800\"", "\"x\\uDC00y\"", "\"\\ud83d\\ud83d\"",
                "\"\\ude00\\ud83d\"" })
            {
                try
                {
                    Profile.ParseConfig("{\"station\": 1, \"profiles\": {" + literal + ": {}}}");
                    Check(false, "refused: " + literal);
                }
                catch (StationError err)
                {
                    Check("station_config_invalid" == err.Code, "code");
                    Check("station_config_invalid: station.json has an unpaired surrogate "
                        + "escape in " + literal == err.Message, err.Message);
                }
            }
            var config = Profile.ParseConfig("{\"pair\": \"\\ud83d\\ude00\", "
                + "\"text\": \"\\\\ud800\"}");
            Check("\U0001F600" == (string)config["pair"], "an escaped pair is one character");
            Check("\\ud800" == (string)config["text"], "an escaped backslash is no escape");

            string dir = Path.Combine(Path.GetTempPath(), "station-surrogate-" + Guid.NewGuid());
            Directory.CreateDirectory(Path.Combine(dir, ".git"));
            string file = Path.Combine(dir, "station.json");
            File.WriteAllText(file, "{\"station\": 1, \"profiles\": {\"x\\ud800\": {}}}");
            try
            {
                Profile.LoadConfig(dir);
                Check(false, "LoadConfig refuses it");
            }
            catch (StationError err)
            {
                Check("station_config_invalid: station.json at " + file
                    + " has an unpaired surrogate escape in \"x\\ud800\"" == err.Message,
                    err.Message);
            }
            finally
            {
                Directory.Delete(dir, true);
            }
        });

        // The corpus is JSON text, so it cannot carry these bytes.
        TestCase("config: station.json is read as UTF-8, and refused when it is not", () =>
        {
            string dir = Path.Combine(Path.GetTempPath(), "station-utf8-" + Guid.NewGuid());
            Directory.CreateDirectory(Path.Combine(dir, ".git"));
            string file = Path.Combine(dir, "station.json");
            Func<byte[], byte[]> doc = note => System.Linq.Enumerable.ToArray(System.Linq.Enumerable.Concat(
                System.Linq.Enumerable.Concat(System.Text.Encoding.UTF8.GetBytes(
                    "{ \"station\": 1, \"profiles\": { \"default\": { \"sdk\": { \"joplin\": "
                    + "{ \"options\": { \"note\": \""), note),
                System.Text.Encoding.UTF8.GetBytes("\" } } } } } }")));
            try
            {
                File.WriteAllBytes(file, doc(System.Text.Encoding.UTF8.GetBytes("\u00e9\U0001F600")));
                var note = Descriptor.GetProp(Descriptor.GetProp(Descriptor.GetProp(Descriptor.GetProp(
                    Descriptor.GetProp(Descriptor.GetProp(Profile.LoadConfig(dir), "profiles"), "default"),
                    "sdk"), "joplin"), "options"), "note");
                Check("\u00e9\U0001F600" == (string)note, "raw UTF-8 reads as its characters");

                var notUtf8 = new (string Shape, byte[] Bytes)[]
                {
                    ("stray", new byte[] { 0xe9 }),
                    ("overlong", new byte[] { 0xc0, 0xaf }),
                    ("surrogate", new byte[] { 0xed, 0xa0, 0x80 }),
                    ("outofrange", new byte[] { 0xf4, 0x90, 0x80, 0x80 }),
                    ("truncated", new byte[] { 0xf0, 0x9f, 0x98 }),
                };
                foreach (var (shape, bytes) in notUtf8)
                {
                    File.WriteAllBytes(file, doc(bytes));
                    try
                    {
                        Profile.LoadConfig(dir);
                        Check(false, shape + " is refused");
                    }
                    catch (StationError err)
                    {
                        Check("station_config_invalid: station.json at " + file + " is not UTF-8"
                            == err.Message, shape + ": " + err.Message);
                    }
                }

                File.WriteAllBytes(file, System.Linq.Enumerable.ToArray(System.Linq.Enumerable.Concat(
                    new byte[] { 0xef, 0xbb, 0xbf }, doc(System.Text.Encoding.UTF8.GetBytes("ok")))));
                try
                {
                    Profile.LoadConfig(dir);
                    Check(false, "a byte order mark is refused");
                }
                catch (StationError err)
                {
                    Check(err.Message.Contains(" is not valid JSON: "), err.Message);
                }
            }
            finally
            {
                Directory.Delete(dir, true);
            }
        });

        TestCase("open: a station.json holds an object, or null for no config", () =>
        {
            string dir = Path.Combine(Path.GetTempPath(), "station-config-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(dir);
            string invalid = "station_config_invalid: Expected field station to be exactly "
                + "equal to 1, but found no value.; Expected map, but found ";
            var texts = new (string Text, string Found)[]
            {
                ("null", null), (" \r\n{ }\t", null), ("[]", "list: []."), (" [1]", "list: [1]."),
                ("1", "integer: 1."), ("\"{\"", "string: {."), ("true", "boolean: true."),
            };
            try
            {
                foreach (var (text, found) in texts)
                {
                    File.WriteAllText(Path.Combine(dir, "station.json"), text);
                    string said = null;
                    try
                    {
                        new Station(Map("folder", dir, "proxy", "off"));
                    }
                    catch (StationError err)
                    {
                        said = err.Message;
                    }
                    Check((null == found ? null : invalid + found) == said, text + ": " + said);
                }
            }
            finally
            {
                Directory.Delete(dir, true);
            }
        });

        TestCase("events: ring overflow drops oldest, counted", () =>
        {
            var buffer = new EventBuffer(2);
            buffer.Emit(Map("t", 1L, "kind", "station"));
            buffer.Emit(Map("t", 2L, "kind", "station"));
            buffer.Emit(Map("t", 3L, "kind", "station"));
            var events = buffer.Events();
            Check(2 == events.Count, "ring bounded");
            Check(2L.Equals(events[0]["t"]), "oldest dropped");
            Check(1L.Equals(buffer.Status()["dropped"]), "drop counted");
        });

        TestCase("events: a throwing tap never fails the emitter", () =>
        {
            var buffer = new EventBuffer();
            var seen = new List<object>();
            buffer.Tap(ev => throw new InvalidOperationException("tap boom"));
            Action off = buffer.Tap(ev => seen.Add(ev));
            buffer.Emit(Map("kind", "station"));
            Check(1 == seen.Count, "tap saw the event");
            off();
            buffer.Emit(Map("kind", "station"));
            Check(1 == seen.Count, "unsubscribed");
        });

        TestCase("broker: miss is station_secret_no_value, scrub has no floor", () =>
        {
            var broker = new SecretBroker(Vals(
                Map("kind", "memory", "values", Map("A_APIKEY", "xy"))));
            Check("xy" == broker.Value("a", "a.apikey"), "resolves");
            // Exact-value scrub, even below sekreto's four-character floor.
            Check("k=[redacted];" == broker.Scrub("k=xy;"), "floor-less scrub");
            try
            {
                broker.Value("b", "b.apikey");
                Check(false, "miss should throw");
            }
            catch (StationError err)
            {
                Check("station_secret_no_value" == err.Code, "miss code");
            }
        });

        TestCase("broker: a memory store's number is its text, and a null falls through", () =>
        {
            SecretBroker broker = ChainBroker(
                Map("kind", "memory", "values", Map("PAD_APIKEY", 1e-7, "ODD_APIKEY", null)),
                Map("kind", "memory", "values", new Dictionary<string, string>
                {
                    ["PAD_APIKEY"] = "weaker", ["ODD_APIKEY"] = "odd-key",
                }));
            Check("1e-7" == broker.Value("pad", "pad.apikey"), "the number");
            Check("odd-key" == broker.Value("odd", "odd.apikey"), "the null");
            Check("k=[redacted]" == broker.Scrub("k=1e-7"), "scrubbed as it was sent");
        });

        TestCase("broker: an empty chain asks no store", () =>
        {
            Environment.SetEnvironmentVariable("PAD_APIKEY", "from-env");
            try
            {
                ChainBroker().Value("pad", "pad.apikey");
                Check(false, "an empty chain should throw");
            }
            catch (StationError err)
            {
                Check("station_secret_no_value" == err.Code, err.Code);
            }
            finally
            {
                Environment.SetEnvironmentVariable("PAD_APIKEY", null);
            }
        });

        TestCase("broker: a store that cannot be read fails the lookup, and an absent one is a miss", () =>
        {
            string dir = Path.Combine(Path.GetTempPath(), "station-unread-" + Guid.NewGuid());
            foreach (string at in new[] { "folder/PAD_APIKEY", "folder/.env", "locked/deep" })
            {
                Directory.CreateDirectory(Path.Combine(dir, at));
            }
            File.CreateSymbolicLink(Path.Combine(dir, "loop"), Path.Combine(dir, "loop"));
            File.WriteAllText(Path.Combine(dir, "plain"), "");
            File.SetUnixFileMode(Path.Combine(dir, "locked"), UnixFileMode.None);
            try
            {
                var unread = new List<string> { "loop", "loop/deep", "folder" };
                if (!Directory.Exists(Path.Combine(dir, "locked/deep"))) // root enters any folder
                {
                    unread.AddRange(new[] { "locked", "locked/deep" });
                }
                foreach (string at in unread.Concat(new[] { "absent/deep", "plain", "plain/deep" }))
                {
                    foreach (var store in new[]
                    {
                        Map("kind", "file", "dir", Path.Combine(dir, at)),
                        Map("kind", "dotenv", "file", Path.Combine(dir, at, ".env")),
                        Map("kind", "dotenv", "file", Path.Combine(dir, at)),
                    })
                    {
                        string got;
                        try
                        {
                            got = ChainBroker(store, Map("kind", "memory", "values", Map("PAD_APIKEY", "weaker")))
                                .Value("pad", "pad.apikey");
                        }
                        catch (StationError err)
                        {
                            Check(err.Message.Contains("provider cannot read"), err.Message);
                            got = err.Code;
                        }
                        Check((unread.Contains(at) ? "station_secret_error" : "weaker") == got,
                            string.Join(" ", store.Values) + ": " + got);
                    }
                }
            }
            finally
            {
                File.SetUnixFileMode(Path.Combine(dir, "locked"),
                    UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
                Directory.Delete(dir, true);
            }
        });

        TestCase("broker: a memory store reads a map the application fills in after open", () =>
        {
            var values = Map("PAD_APIKEY", null);
            SecretBroker broker = ChainBroker(Map("kind", "memory", "values", values));
            values["PAD_APIKEY"] = "filled";
            Check("filled" == broker.Value("pad", "pad.apikey"), "filled");
        });

        TestCase("broker: every form is matched against the original text", () =>
        {
            foreach (string[] held in new[] { new[] { "%", "secret!" }, new[] { "secret!", "%" } })
            {
                var broker = new SecretBroker(Vals());
                broker.Hoist("a", held[0]);
                broker.Hoist("b", held[1]);
                string got = broker.Scrub("token=secret%21");
                Check("token=[redacted]" == got, string.Join(" ", held) + ": " + got);
            }
            var overlap = new SecretBroker(Vals());
            overlap.Hoist("a", "ab!");
            overlap.Hoist("b", "!c");
            string spans = overlap.Scrub("x=ab%21c&y=!c");
            Check("x=[redacted]&y=[redacted]" == spans, "one span: " + spans);
        });

        TestCase("broker: sekreto's own redact cannot hide an encoded form", () =>
        {
            var broker = new SecretBroker(Vals(
                Map("kind", "memory", "values", Map("SCRUB_APIKEY", "abcd"))));
            Check("abcd" == broker.Value("scrub", "scrub.apikey"), "resolves");
            broker.Hoist("other", "abcd!x");
            string got = broker.Scrub("k=abcd%21x");
            Check("k=[redacted]" == got, "sekreto runs second: " + got);
        });

        // Each text is the canonical's, from JSON.stringify.
        TestCase("canonical: a number is written as the canonical writes it", () =>
        {
            var cases = new (object, string)[] {
                (long.MaxValue, "9223372036854776000"),
                (long.MinValue, "-9223372036854776000"),
                (9007199254740991L, "9007199254740991"),
                (4611686018427387904L, "4611686018427388000"),
                (ulong.MaxValue, "18446744073709552000"),
                (1e19, "10000000000000000000"),
                (1e20, "100000000000000000000"),
                (1e21, "1e+21"),
                (9.5e21, "9.5e+21"),
                (1.5e300, "1.5e+300"),
                (double.MaxValue, "1.7976931348623157e+308"),
                (double.Epsilon, "5e-324"),
                (1e-7, "1e-7"),
                (-2.5e-10, "-2.5e-10"),
                (0.000001, "0.000001"),
                (0.1 + 0.2, "0.30000000000000004"),
                (123456.789, "123456.789"),
                (-123.456, "-123.456"),
                (1.5, "1.5"),
                (100, "100"),
                (-0.0, "0"),
                (12.5m, "12.5"),
                (double.PositiveInfinity, "null"),
                (double.NegativeInfinity, "null"),
                (double.NaN, "null"),
            };
            foreach (var (num, text) in cases)
            {
                string got = Descriptor.CanonicalSerialize(num);
                Check(text == got, num.GetType().Name + " " + text + ": " + got);
            }

            // The text of long's maximum reads as one past its range.
            string read = Descriptor.CanonicalSerialize(Profile.ParseConfig(
                "{\"limit\": 9223372036854775807, \"near\": 9007199254740993}"));
            Check("{\"limit\":9223372036854776000,\"near\":9007199254740992}" == read, read);
        });

        TestCase("canonical: a surrogate with no partner is escaped, a pair is kept", () =>
        {
            string got = Descriptor.CanonicalSerialize("a\ud800b\udc00\ud83d\ude00");
            Check("\"a\\ud800b\\udc00\ud83d\ude00\"" == got, "text");
            // Node sorts such a surrogate as U+FFFD, so the two here are
            // equal and keep their order.
            got = Descriptor.CanonicalSerialize(Map("\ud83d\ude00", 1, "\uffff", 2,
                "\udfff", 3, "\ud800", 4, "\ue000", 5));
            Check("{\"\ue000\":5,\"\\udfff\":3,\"\\ud800\":4,\"\uffff\":2,\"\ud83d\ude00\":1}" == got,
                "names");
            // List.Sort would swap the two.
            got = Descriptor.CanonicalSerialize(Map("\udfff", 1, "\ud800", 2, "a", 3));
            Check("{\"a\":3,\"\\udfff\":1,\"\\ud800\":2}" == got, "three names");
        });

        TestCase("feature options: a refused value is shown in the order it was written", () =>
        {
            string got = Feature.CheckFeatures(
                Map("test", Map("net", Map("b", 1, "a", 1e-7))),
                Map("features", new List<object> { Map("name", "test", "options", Map("net", "none")) }))[0].Message;
            Check(got.EndsWith("found map: {\"b\":1,\"a\":1e-7}", StringComparison.Ordinal), got);
        });

        TestCase("open: idempotent ambient, conflicting reopen fails", () =>
        {
            Station.Reset();
            try
            {
                Station one = Station.Open(Map("config", null));
                Check(ReferenceEquals(one, Station.Open(Map("config", null))),
                    "same instance");
                Check(ReferenceEquals(one, Station.Current()), "Current() is the ambient");
                try
                {
                    Station.Open(Map("config", null, "profile", "prod"));
                    Check(false, "conflicting open must fail");
                }
                catch (StationError err)
                {
                    Check("station_open_conflict" == err.Code, "conflict code");
                }
                one.Close();
                Check(null == Station.Current(), "Close() of the ambient resets it");
            }
            finally
            {
                Station.Reset();
            }
        });

        TestCase("options: activation entry carries the handle", () =>
        {
            Station st = MemoryStation(Map(), null);
            var options = st.Options(Map("base", "http://x:1"));
            var entry = Descriptor.AsMap(Descriptor.GetProp(options["feature"], "station"));
            Check(true.Equals(entry["active"]), "active");
            Check(entry["station"] is Station.Handle && ReferenceEquals(st, Station.From(entry)),
                "a handle to this station rides the options");
            Check("http://x:1".Equals(options["base"]), "caller opts kept");
        });

        TestCase("options: construction takes the key out, and the options reach no Station", () =>
        {
            Station st = MemoryStation(Map(), null);
            var options = st.Options(Map("apikey", "exposure-key-101", "token", "t-102"));
            Check(!options.ContainsKey("apikey") && !options.ContainsKey("token"),
                "construction takes every credential option out");
            Check(!System.Text.Json.JsonSerializer.Serialize(options).Contains("exposure-key-101"),
                "the options serialise without the key");
            Check(!ReachesStation(options), "the options reach no Station");
            var entry = Descriptor.AsMap(Descriptor.GetProp(options["feature"], "station"));
            Check(ReferenceEquals(st, Station.From(entry)), "the handle names this station");
        });

        TestCase("options: a named construction places the placeholder", () =>
        {
            Station.ResetFactories();
            try
            {
                Station.Provide("pad", new Factory(SdkConfig("Pad", "pad"), o => new object()));
                Station st = MemoryStation(Map(), Map("pad", Map()));
                var built = st.Options("pad", Map("apikey", "named-key-103"));
                Check("[station:pad]".Equals(built.GetValueOrDefault("apikey")),
                    "the placeholder where the SDK reads its key");
                var entry = Descriptor.AsMap(Descriptor.GetProp(built["feature"], "station"));
                Check("{}" == Descriptor.CanonicalSerialize(entry["calleropts"]),
                    "calleropts keeps no credential");

                var before = new Dictionary<string, object>(built);
                st.FeatureBinding(new object(), new List<string> { "station" }, null,
                    SdkConfig("Pad", "pad"), built, entry);
                Check(Unchanged(before, built), "binding writes nothing");
                string warns = string.Join("|", WarningsOf(st, "pad"));
                Check("a resident credential [apikey] was hoisted out of the SDK's options into the "
                    + "broker, for instance \"pad\", which places it on each request; prefer "
                    + "configuring the secret name and letting sekreto resolve it" == warns,
                    "one warning, with no fix to name: " + warns);
                Check("x [redacted] y" == st.Redact("x named-key-103 y"), "the hoisted key is held");
            }
            finally
            {
                Station.ResetFactories();
            }
        });

        TestCase("options: a key station did not put in the options is held, and named", () =>
        {
            Station.Reset();
            try
            {
                Station st = Station.Open(Map("config", Map("station", 1, "profiles", Map("default",
                    Map("secrets", Map("providers", Vals(Map("kind", "memory", "values", Map())))))),
                    "proxy", "off"));
                var options = Map("apikey", "own-key-104", "feature", Map("station", Map("active", true)));
                var fopts = Descriptor.AsMap(Descriptor.GetProp(options["feature"], "station"));
                Check(ReferenceEquals(st, Station.From(fopts)), "the ambient station");
                var binding = st.FeatureBinding(new object(), new List<string> { "station" }, null,
                    SdkConfig("Pad", "pad"), options, fopts);
                Check("pad".Equals(binding["plugin"]), "bound");
                Check("own-key-104".Equals(options["apikey"]), "the SDK keeps its own key");
                string warns = string.Join("|", WarningsOf(st, null));
                Check("the SDK's options [apikey] hold a credential station did not put there, which "
                    + "the SDK places itself and station holds only to scrub; construct the SDK "
                    + "through station to have it hold the credential" == warns,
                    "the warning names the fix: " + warns);
                Check("x [redacted] y" == st.Redact("x own-key-104 y"), "held only to scrub");
            }
            finally
            {
                Station.Reset();
            }
        });

        TestCase("options: a named instance is constructed with its block's options", () =>
        {
            Station st = MemoryStation(Map("TEST_PLUG_EU_APIKEY", "eu-key"), Map(
                "test-plug", Map("options", Map("prefix", "/default")),
                "test-plug$eu", Map("base", "http://eu.example:1",
                    "options", Map("prefix", "/eu", "suffix", ".json"))));
            var options = st.Options("test-plug$eu", Map("suffix", ".xml"));
            Check("/eu".Equals(options.GetValueOrDefault("prefix")),
                "the block's options reach the SDK");
            Check(".xml".Equals(options.GetValueOrDefault("suffix")),
                "the caller's options win, key by key");
            Check("http://eu.example:1".Equals(options.GetValueOrDefault("base")),
                "the block's base");

            var binding = Bind(st, new object(), options);
            Check("test-plug$eu".Equals(binding["plugin"]),
                "registered under the named ref: " + binding["plugin"]);
            Check("test_plug_eu.apikey".Equals(binding["secretname"]),
                "the instance's own secret name: " + binding["secretname"]);
            Check("[station:test-plug$eu]".Equals(binding["placeholder"]),
                "the instance's placeholder");
            Check(!options.ContainsKey("apikey"), "binding writes nothing into the options");

            var sent = new List<object>();
            st.Transport("test-plug$eu", "http://eu.example:1/api/todo",
                Map("headers", Map("authorization", "[station:test-plug$eu]")), true, null,
                (url, def) =>
                {
                    sent.Add(Descriptor.GetProp(def["headers"], "authorization"));
                    return Map("status", 200);
                });
            Check("eu-key".Equals(sent[0]), "the instance's credential on the wire");

            var plain = Bind(st, new object(), st.Options(Map()));
            Check("test-plug".Equals(plain["plugin"]), "the default instance keeps its slug");
        });

        TestCase("options: the list form keeps its order, with station in its pinned place", () =>
        {
            Station st = MemoryStation(Map(), Map(
                "test-plug", Map(), "test-plug$eu", Map("options", Map("prefix", "/eu"))));
            var retry = Map("name", "retry", "active", true);
            var test = Map("name", "test", "active", true);
            Func<object, string> names = feature => string.Join(",",
                ((List<object>)feature).Select(f => Descriptor.GetProp(f, "name")));

            var bare = st.Options(Map("feature", new List<object> { retry }))["feature"];
            Check("station,retry" == names(bare), "station first without test: " + names(bare));
            Check(true.Equals(Descriptor.GetProp(((List<object>)bare)[0], "active")),
                "station is active");

            var tested = st.Options(Map("feature", new List<object> { test, retry }))["feature"];
            Check("test,station,retry" == names(tested), "station right after test: " + names(tested));

            var moved = st.Options(Map("feature", new List<object> {
                retry, Map("name", "station", "instance", "test-plug$eu"), test }));
            Check("retry,test,station" == names(moved["feature"]),
                "the caller's entry moves: " + names(moved["feature"]));
            Check("test-plug$eu".Equals(
                Descriptor.GetProp(((List<object>)moved["feature"])[2], "instance")), "and is kept");
            Check("/eu".Equals(moved.GetValueOrDefault("prefix")),
                "the instance is read from the list");
        });

        TestCase("options: a top-level instance or full-ref as names the instance", () =>
        {
            Station st = MemoryStation(Map(), Map(
                "test-plug$eu", Map("options", Map("prefix", "/eu"))));
            foreach (string key in new[] { "instance", "as" })
            {
                var options = st.Options(Map(key, "test-plug$eu"));
                Check("/eu".Equals(options.GetValueOrDefault("prefix")), "named by " + key);
                Check(!options.ContainsKey("instance") && !options.ContainsKey("as"),
                    key + " is not an SDK option");
                var entry = Descriptor.AsMap(Descriptor.GetProp(options["feature"], "station"));
                Check("test-plug$eu".Equals(entry.GetValueOrDefault(key)),
                    key + " rides the station entry");
            }

            var lead = st.Options("test-plug$eu", Map("instance", "test-plug$us"));
            Check("/eu".Equals(lead.GetValueOrDefault("prefix")),
                "the leading name outranks a top-level instance");

            var tagged = st.Options(Map("as", "eu"));
            Check(!tagged.ContainsKey("prefix"), "a bare tag waits for the SDK's api");
            Check("test-plug$eu".Equals(Bind(st, new object(), tagged)["plugin"]),
                "and resolves against it at binding");

            try
            {
                Bind(st, new object(), st.Options("other$eu", Map()));
                Check(false, "a ref naming another api must fail");
            }
            catch (StationError err)
            {
                Check("station_instance_api" == err.Code, "instance api code");
            }
        });

        TestCase("open: a key no SDK could bind under is refused, not half applied", () =>
        {
            string Refusal(Dictionary<string, object> profiles)
            {
                try
                {
                    new Station(Map("config", Map("station", 1L, "profiles", profiles)));
                }
                catch (StationError err)
                {
                    Check("station_instance_api" == err.Code, "code: " + err.Code);
                    return err.Message;
                }
                Check(false, "refused");
                return null;
            }

            const string nameRule = "a name starts with a letter or `@` and uses "
                + "`[a-zA-Z0-9.~_-/]`, max 1024";

            string empty = Refusal(Map("default",
                Map("sdk", Map("stripe$", Map("secret", "custom.apikey")))));
            Check("station_instance_api: profile \"default\" sdk \"stripe$\": an empty tag "
                + "is written without its `$`, so the key is \"stripe\" (§6.1)" == empty, empty);

            string badname = Refusal(Map("default", Map("sdk", Map("bad key", Map()))));
            Check("station_instance_api: profile \"default\" sdk \"bad key\": invalid instance "
                + "name \"bad key\": " + nameRule + " (§6.1)" == badname, badname);

            string badtag = Refusal(Map("default", Map("sdk", Map("stripe$a/b", Map()))));
            Check("station_instance_api: profile \"default\" sdk \"stripe$a/b\": invalid instance "
                + "tag \"a/b\": a tag uses `[a-zA-Z0-9.~_-]`, max 1024 (§6.1)" == badtag, badtag);

            string apikey = Refusal(Map("default", Map("api", Map("stripe$live", Map()))));
            Check("station_instance_api: profile \"default\" api \"stripe$live\": an api block "
                + "is keyed by a name, and " + nameRule + " (§3.1)" == apikey, apikey);

            string together = Refusal(Map(
                "prod", Map("sdk", Map("bad key", Map())),
                "default", Map("sdk", Map("x$", Map()), "api", Map("a$b", Map()))));
            Check(together.StartsWith("station_instance_api: profile \"default\" api \"a$b\"")
                && together.Contains("; profile \"default\" sdk \"x$\"")
                && together.EndsWith("profile \"prod\" sdk \"bad key\": invalid instance name "
                    + "\"bad key\": " + nameRule + " (§6.1)"), together);

            new Station(Map("config", Map("station", 1L, "profiles",
                Map("default", Map("sdk", Map("stripe$live", Map())))))).Close();
        });

        TestCase("close: warns of a declared instance never built and an api block no instance uses", () =>
        {
            var st = new Station(Map("config", Map("station", 1L, "profiles", Map("default", Map(
                "secrets", Map("providers", Vals(Map("kind", "memory", "values",
                    Map("TEST_PLUG_APIKEY", "k", "BILLING_APIKEY", "k")))),
                "api", Map("test-plug", Map(), "tset-plug", Map(), "pets", Map(), "billing", Map()),
                "sdk", Map("test-plug$eu", Map(), "test-plug$us", Map(),
                    "pets$off", Map("active", false)))))));
            Bind(st, new object(), st.Options("test-plug$eu", Map()));
            var billing = st.Options(Map());
            st.FeatureBinding(new object(), new List<string> { "station" }, null,
                SdkConfig("Billing", "billing"), billing,
                Descriptor.AsMap(Descriptor.GetProp(billing["feature"], "station")));
            int before = st.Events().Count;
            st.Close();
            var warns = new List<string>();
            foreach (var ev in st.Events().GetRange(before, st.Events().Count - before))
            {
                if ("station".Equals(ev["kind"])
                    && ev.GetValueOrDefault("meta") is Dictionary<string, object> meta
                    && meta.GetValueOrDefault("warn") is string warn)
                {
                    warns.Add(warn);
                }
            }
            string got = string.Join("|", warns);
            Check("declared instance \"test-plug$us\" was never built"
                + "|api block \"tset-plug\" is referenced by no instance" == got, got);
        });

        TestCase("binding: registers, hoists what construction took, writes nothing", () =>
        {
            Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "real-key-1"), null);
            var client = new object();
            var options = st.Options(Map("apikey", "resident-key"));
            var before = new Dictionary<string, object>(options);
            var binding = Bind(st, client, options);
            Check("test-plug".Equals(binding["plugin"]), "slug");
            Check("R1".Equals(binding["rung"]), "rung");
            Check("[station:test-plug]".Equals(binding["placeholder"]), "the instance's placeholder");
            Check(Unchanged(before, options), "binding writes nothing into the options");
            List<string> warns = WarningsOf(st, "test-plug");
            Check(1 == warns.Count, "one warning: " + string.Join("|", warns));
            Check(warns[0].StartsWith("a resident credential [apikey] was hoisted", StringComparison.Ordinal),
                "the hoist warning: " + warns[0]);
            Check("x [redacted] y" == st.Redact("x resident-key y"),
                "hoisted value scrubbed");
            var sent = new List<object>();
            st.Transport("test-plug", "http://localhost:8000/api/todo", Map("headers", Map()), true,
                null, (url, def) =>
                {
                    sent.Add(Descriptor.GetProp(def["headers"], "authorization"));
                    return Map("status", 200);
                });
            Check(1 == sent.Count && "resident-key".Equals(sent[0]),
                "the hoisted key, where the SDK placed none");
            // Same client, second arrival: inert.
            Check(null == Bind(st, client, options), "idempotent per client");
            // A second client of the same SDK: refused.
            try
            {
                Bind(st, new object(), st.Options(Map()));
                Check(false, "second client must fail");
            }
            catch (StationError err)
            {
                Check("station_bound_twice" == err.Code, "bound twice code");
            }
        });

        TestCase("binding: a Basic profile names both credentials by position, "
            + "and the station option replaces them whole", () =>
        {
            Check("lob.user alice:open sesame" == BasicSent(Vals("lob.user", "lob.pass"), null),
                "a list names both");
            Check("lob.user alice:derived" == BasicSent(Vals("lob.user"), null),
                "a list of one derives the second");
            Check("lob.user alice:derived" == BasicSent("lob.user", null), "a string is a list of one");
            Check("lob.admin root:derived" == BasicSent(Vals("lob.user", "lob.pass"), "lob.admin"),
                "the option replaces the list whole");
            Check("lob.user alice:open sesame" == BasicSent(Vals("lob.user", "lob.pass"), ""),
                "an empty option is unset");
            Check("lob.admin root:open sesame" == BasicSent("lob.user", Vals("lob.admin", "lob.pass")),
                "an option list names both");
        });

        TestCase("binding: a station secret option that is not a name or a list of names "
            + "fails construction, whatever the rung", () =>
        {
            const string where = "instance \"lob\" feature \"station\" option \"secret\": ";
            object[][] refused = {
                new object[] { 3, "station_secret_name: " + where + "secret name rejected by sekreto: 3" },
                new object[] { Vals("lob.user", 7),
                    "station_secret_name: " + where + "second secret name rejected by sekreto: 7" },
                new object[] { Vals("a.b", "c.d", "e.f"),
                    "station_config_invalid: " + where + "secret lists 3 secret names" },
            };
            foreach (bool auth in new[] { true, false })
            {
                foreach (object[] row in refused)
                {
                    Station st = MemoryStation(Map(), Map("lob", Map()));
                    Dictionary<string, object> config = BasicConfig();
                    if (!auth)
                    {
                        config["options"] = Map("server", Map());
                    }
                    try
                    {
                        st.FeatureBinding(new object(), new List<string> { "station" }, null, config,
                            Map(), Map("instance", "lob", "secret", row[0]));
                        Check(false, "the option must be refused: " + Attach.JsonText(row[0]));
                    }
                    catch (StationError err)
                    {
                        Check(err.Message.StartsWith((string)row[1], StringComparison.Ordinal),
                            "refused as a profile's secret is: " + err.Message);
                    }
                    Check(0 == st.Plugins().Count, "and nothing is bound");
                    st.Close();
                }
            }
        });

        TestCase("binding: policy.allow is station's to enforce, not the SDK's", () =>
        {
            Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "k"), Map(
                "test-plug", Map("policy", Map(
                    "allow", Map("op", Vals("list", "load"), "method", Vals("GET"))))));
            var options = st.Options(Map("allow", Map("op", "everything")));
            Bind(st, new object(), options);
            Check("everything".Equals(Descriptor.GetProp(options["allow"], "op")),
                "the SDK's options are its own");

            StationError refused = st.Refused("test-plug", new Allow.OpRef("todo", "create", null), "c7");
            Check(null != refused && "station_op_allow" == refused.Code, "refused before its request");
            Check("station_op_allow: operation \"todo.create\" denied by the allow.op policy of "
                + "plugin \"test-plug\"" == refused.Message, "the message names the operation");
            var last = st.Events()[st.Events().Count - 1];
            Check("error".Equals(last["kind"]), "an error event");
            Check("c7".Equals(last["corr"]), "with the operation's corr");
            Check(null == st.Refused("test-plug", new Allow.OpRef("todo", "list", null), null),
                "an admitted operation passes");
            Check(null == st.Refused("test-plug", new Allow.OpRef(null, "direct", null), null),
                "raw access is refused at the transport");
            Check(null == st.Refused("test-plug", null, null), "no operation, no check");

            int sent = 0;
            foreach (object[] c in new[] {
                new object[] { new Allow.OpRef(null, "direct", null), "GET", "station_op_allow" },
                new object[] { new Allow.OpRef("todo", "load", null), "POST", "station_method_allow" },
                new object[] { new Allow.OpRef("todo", "load", null), "GET", null } })
            {
                string code = null;
                try
                {
                    st.Transport("test-plug", "http://localhost:8000/api/todo",
                        Map("method", c[1], "headers", Map()), false, null, false, (Allow.OpRef)c[0],
                        (url, def) =>
                        {
                            sent++;
                            return Map("status", 200);
                        });
                }
                catch (StationError err)
                {
                    code = err.Code;
                }
                Check(Equals(code, c[2]), ((Allow.OpRef)c[0]).Name + " " + c[1] + ": " + code);
            }
            Check(1 == sent, "only the admitted request is sent");
        });

        // An older generated feature calls either shorter Transport.
        TestCase("binding: an adapter that names no operation is refused where allow.op is set", () =>
        {
            foreach (object[] c in new[] {
                new object[] { Map("op", Vals("list", "load")), "GET", "station_op_allow" },
                new object[] { Map("op", Vals("*")), "GET", "station_op_allow" },
                new object[] { Map("op", Vals("list"), "method", Vals("GET")), "POST", "station_op_allow" },
                new object[] { Map("method", Vals("GET")), "POST", "station_method_allow" },
                new object[] { Map("method", Vals("GET")), "GET", null },
                new object[] { Map(), "GET", null } })
            {
                foreach (bool streams in new[] { false, true })
                {
                    Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "k"), Map(
                        "test-plug", Map("policy", Map("allow", c[0]))));
                    Bind(st, new object(), st.Options(Map()));
                    int sent = 0;
                    Station.TransportFunc inner = (url, def) =>
                    {
                        sent++;
                        return Map("status", 200);
                    };
                    var def = Map("method", c[1], "headers", Map());
                    StationError refused = null;
                    try
                    {
                        if (streams)
                        {
                            st.Transport("test-plug", "http://localhost:8000/api/todo", def, true, "c9", true, inner);
                        }
                        else
                        {
                            st.Transport("test-plug", "http://localhost:8000/api/todo", def, true, "c9", inner);
                        }
                    }
                    catch (StationError err)
                    {
                        refused = err;
                    }
                    string what = c[1] + " " + c[2] + " " + streams;
                    Check(Equals(refused?.Code, c[2]), what + ": " + refused?.Code);
                    Check((null == c[2] ? 1 : 0) == sent, "a refused request is not sent: " + what);
                    if ("station_op_allow".Equals(c[2]))
                    {
                        Check("station_op_allow: every operation denied: the allow.op policy of plugin "
                            + "\"test-plug\" cannot be checked, since its SDK was generated before station "
                            + "0.6.0 and names no operation; generate the SDK again" == refused.Message,
                            "the message says what to do: " + refused.Message);
                        var last = st.Events()[st.Events().Count - 1];
                        Check("error".Equals(last["kind"]), "an error event");
                        Check("c9".Equals(last["corr"]), "with the operation's corr");
                    }
                }
            }
        });

        TestCase("binding: inert base entries are skipped by the guard", () =>
        {
            // The generated MakeFeature's default case absorbs an unknown
            // activation name as an inert BaseFeature (Name "base") - it
            // occupies a Features slot but never wraps the transport, so the
            // position guard must tolerate it wherever it sits (csharp seam:
            // expected position comes from the wrapping list, not raw
            // adjacency).
            Station st = MemoryStation(Map(), null);
            var binding = st.FeatureBinding(new object(),
                new List<string> { "test", "base", "station" },
                null, SdkConfig("TestPlug", "test-plug"), Map("feature", Map()), Map());
            Check(null != binding, "stray base between test and station tolerated");
        });

        TestCase("transport: copy-on-inject swaps only the sent copy", () =>
        {
            Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "real-key-2"), null);
            var options = st.Options(Map());
            Bind(st, new object(), options);

            var headers = Map("authorization", "[station:test-plug]");
            var fetchdef = Map("method", "GET", "headers", headers);
            var sent = new List<object>();
            object res = st.Transport("test-plug", "http://localhost:8000/api/todo",
                fetchdef, true, "c1", (url, def) =>
                {
                    sent.Add(Descriptor.GetProp(def["headers"], "authorization"));
                    return Map("status", 200, "headers", Map("content-length", "12"));
                });
            Check("real-key-2".Equals(sent[0]), "real value on the wire");
            Check("[station:test-plug]".Equals(headers["authorization"]),
                "caller's fetchdef keeps the placeholder");
            Check(res is Dictionary<string, object>, "response returned");

            Dictionary<string, object> http = null;
            foreach (var ev in st.Events())
            {
                if ("http".Equals(ev.GetValueOrDefault("kind")))
                {
                    http = ev;
                }
            }
            Check(null != http, "http event emitted");
            Check("c1".Equals(http["corr"]), "correlated");
            var hm = Descriptor.AsMap(http["http"]);
            Check(200.Equals(hm["status"]), "wire status");
            Check(12L.Equals(hm["bytes"]), "bytes from content-length");
        });

        TestCase("transport: a query-placed credential reaches the wire encoded, and nothing else", () =>
        {
            Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "tok!en 1"), null);
            Bind(st, new object(), st.Options(Map()));

            string url = "http://localhost:8000/api/todo?fields=id%2Ctitle&token="
                + "%5Bstation%3Atest-plug%5D";
            var fetchdef = Map("url", url, "method", "GET", "headers", Map());
            var sent = new List<object>();
            st.Transport("test-plug", url, fetchdef, true, null, (wireurl, def) =>
            {
                sent.Add(wireurl);
                sent.Add(def["url"]);
                return Map("status", 200);
            });

            string wire = "http://localhost:8000/api/todo?fields=id%2Ctitle&token=tok%21en%201";
            Check(wire.Equals(sent[0]), "the value reaches the wire encoded");
            Check(wire.Equals(sent[1]), "the sent fetchdef url agrees");
            Check(url.Equals(fetchdef["url"]), "caller's fetchdef keeps the placeholder");
            string events = EventText(st);
            Check(!events.Contains("tok%21en%201") && !events.Contains("tok!en 1"),
                "events carry no value");
        });

        TestCase("transport: a transport error quoting the placed URL is scrubbed", () =>
        {
            Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "tok!en 1"), null);
            Bind(st, new object(), st.Options(Map()));

            string url = "http://localhost:8000/api/todo?token=%5Bstation%3Atest-plug%5D";
            Exception caught = null;
            try
            {
                st.Transport("test-plug", url, Map("url", url, "headers", Map()), true, null,
                    (wireurl, def) => throw new InvalidOperationException("failed: GET " + wireurl));
            }
            catch (Exception err)
            {
                caught = err;
            }
            Check(null != caught, "the transport error surfaces");
            Check(!caught.Message.Contains("tok%21en%201"), "scrubbed: " + caught.Message);
            Check(caught.Message.Contains("[redacted]"), "scrub marker: " + caught.Message);
            Check(!EventText(st).Contains("tok%21en%201"), "events carry no value");
        });

        TestCase("transport: a transport error's inner exception chain is scrubbed", () =>
        {
            Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "tok!en 1"), null);
            Bind(st, new object(), st.Options(Map()));

            string url = "http://localhost:8000/api/todo?token=%5Bstation%3Atest-plug%5D";
            Exception caught = null;
            try
            {
                st.Transport("test-plug", url, Map("url", url, "headers", Map()), true, null,
                    (wireurl, def) => throw new InvalidOperationException("fetch failed",
                        new UriFormatException("bad url: " + wireurl)));
            }
            catch (Exception err)
            {
                caught = err;
            }
            Check(null != caught, "the transport error surfaces");
            Check("fetch failed" == caught.Message, "the message reads as it did: " + caught.Message);
            Check(null == caught.InnerException, "an inner exception quoting the URL is dropped");
            Check(!caught.ToString().Contains("tok%21en%201"), "scrubbed: " + caught);
        });

        TestCase("transport: an error quoting only the fetchdef url is scrubbed", () =>
        {
            Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "tok!en 1"), null);
            Bind(st, new object(), st.Options(Map()));

            string defurl = "http://localhost:8000/api/todo?token=%5Bstation%3Atest-plug%5D";
            Exception caught = null;
            try
            {
                st.Transport("test-plug", "http://localhost:8000/api/todo",
                    Map("url", defurl, "headers", Map()), true, null,
                    (wireurl, def) => throw new InvalidOperationException("failed: GET " + def["url"]));
            }
            catch (Exception err)
            {
                caught = err;
            }
            Check(null != caught, "the transport error surfaces");
            Check(!caught.Message.Contains("tok%21en%201"), "scrubbed: " + caught.Message);
            Check(caught.Message.Contains("[redacted]"), "scrub marker: " + caught.Message);
        });

        TestCase("transport: no injection into mock transports", () =>
        {
            Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "real-key-3"), null);
            Bind(st, new object(), st.Options(Map()));
            var sent = new List<object>();
            st.Transport("test-plug", "http://localhost:8000/api/todo",
                Map("headers", Map("authorization", "[station:test-plug]")),
                false, null, (url, def) =>
                {
                    sent.Add(Descriptor.GetProp(def["headers"], "authorization"));
                    return Map("status", 200);
                });
            Check("[station:test-plug]".Equals(sent[0]),
                "placeholder rides through untouched in mock mode");
        });

        TestCase("transport: an http event keeps no userinfo of a URL reported whole", () =>
        {
            Station st = MemoryStation(Map(), null);
            Bind(st, new object(), st.Options(Map()));
            foreach (string url in new[] { "https://u:s3cret@h x/y", "https://u:p@h:99999/x", "https://u:p@ss@h/x" })
            {
                st.Transport("test-plug", url, Map("method", "GET"), false, null,
                    (u, def) => Map("status", 200));
            }
            foreach (var ev in st.Events())
            {
                if ("http".Equals(ev.GetValueOrDefault("kind")))
                {
                    var hm = Descriptor.AsMap(ev["http"]);
                    string shown = hm["host"] + " " + hm["path"];
                    Check(!shown.Contains("s3cret") && !shown.Contains("@"), shown);
                }
            }
        });

        TestCase("transport: a missing secret fails the op with the code", () =>
        {
            Station st = MemoryStation(Map(), null);
            Bind(st, new object(), st.Options(Map()));
            try
            {
                st.Transport("test-plug", "http://localhost:8000/api/todo",
                    Map("headers", Map()), true, null, (url, def) => Map("status", 200));
                Check(false, "missing secret must throw");
            }
            catch (StationError err)
            {
                Check("station_secret_no_value" == err.Code, "miss code");
            }
            bool recorded = false;
            foreach (var ev in st.Events())
            {
                recorded = recorded || ("error".Equals(ev.GetValueOrDefault("kind"))
                    && "station_secret_no_value".Equals(
                        Descriptor.GetProp(ev.GetValueOrDefault("err"), "code")));
            }
            Check(recorded, "error event recorded");
        });

        TestCase("transport: hosts policy denies off-list egress, live only", () =>
        {
            Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "k"), Map(
                "test-plug", Map("policy", Map("hosts", Vals("api.good.example")))));
            Bind(st, new object(), st.Options(Map()));
            try
            {
                st.Transport("test-plug", "http://evil.example/x",
                    Map("headers", Map()), true, null, (url, def) => Map("status", 200));
                Check(false, "off-list host must be denied");
            }
            catch (StationError err)
            {
                Check("station_host_allow" == err.Code, "host code");
            }
            // A mock-transport call is not egress; the policy does not fire.
            object res = st.Transport("test-plug", "http://evil.example/x",
                Map("headers", Map()), false, null, (url, def) => Map("status", 200));
            Check(res is Dictionary<string, object>, "mock path unaffected");
        });

        // An IPv6 host keeps its brackets, and neither a port nor the
        // userinfo, a raw `@` in its password among it, reaches the host.
        TestCase("transport: policy mode block refuses with its own code", () =>
        {
            foreach (var policy in new[] { Map("mode", "block"),
                Map("mode", "block", "hosts", Vals("api.good.example")) })
            {
                Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "k"), Map(
                    "test-plug", Map("policy", policy)));
                Bind(st, new object(), st.Options(Map()));
                bool called = false;
                string code = null;
                string message = "";
                try
                {
                    st.Transport("test-plug", "http://api.good.example/x", Map("headers", Map()),
                        true, null, (url, def) =>
                        {
                            called = true;
                            return Map("status", 200);
                        });
                }
                catch (StationError err)
                {
                    code = err.Code;
                    message = err.Message;
                }
                Check(!called, "the transport is not called");
                Check("station_blocked" == code, "code: " + code);
                Check(message.Contains("mode \"block\""), message);
                var codes = new List<object>();
                foreach (var ev in st.Events())
                {
                    if ("error".Equals(ev["kind"]))
                    {
                        codes.Add(Descriptor.GetProp(ev["err"], "code"));
                    }
                }
                Check(1 == codes.Count && "station_blocked".Equals(codes[0]),
                    "one error event: " + string.Join(",", codes));
            }
        });

        TestCase("transport: policy modes that need a proxy fail station_no_proxy", () =>
        {
            foreach (string mode in new[] { "record", "replay", "mock" })
            {
                Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "k"), Map(
                    "test-plug", Map("policy", Map("mode", mode))));
                Bind(st, new object(), st.Options(Map()));
                string code = null;
                try
                {
                    st.Transport("test-plug", "http://api.good.example/x", Map("headers", Map()),
                        true, null, (url, def) => Map("status", 200));
                }
                catch (StationError err)
                {
                    code = err.Code;
                }
                Check("station_no_proxy" == code, mode + ": " + code);
            }
        });

        TestCase("transport: policy mode live or absent passes, and only live is gated", () =>
        {
            var cases = new (Dictionary<string, object> Policy, bool Live)[]
            {
                (Map("mode", "live"), true),
                (Map("hosts", Vals("api.good.example")), true),
                (Map("mode", "block"), false),
            };
            foreach (var c in cases)
            {
                Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "k"), Map(
                    "test-plug", Map("policy", c.Policy)));
                Bind(st, new object(), st.Options(Map()));
                object res = st.Transport("test-plug", "http://api.good.example/x",
                    Map("headers", Map()), c.Live, null, (url, def) => Map("status", 200));
                Check(res is Dictionary<string, object>, "passes");
            }
        });

        TestCase("transport: the hosts policy compares the hostname URL.hostname reads", () =>
        {
            var cases = new (string Host, string Url, bool Allowed)[]
            {
                ("[::1]", "http://[::1]:8080/x", true),
                ("[::1]", "http://[::2]:8080/x", false),
                ("api.test", "https://api.test:443/x", true),
                ("api.test", "https://evil.test:443/x", false),
                ("api.test", "https://u:p@ss@api.test/x", true),
                ("api.test", "https://api.test:x@evil.test/x", false),
                ("api.test", "https://API.TEST/x", true),
                ("api.test", "https://EVIL.TEST/x", false),
            };
            foreach (var c in cases)
            {
                Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "k"), Map(
                    "test-plug", Map("policy", Map("hosts", Vals(c.Host)))));
                Bind(st, new object(), st.Options(Map()));
                string code = null;
                try
                {
                    st.Transport("test-plug", c.Url, Map("headers", Map()), true, null,
                        (url, def) => Map("status", 200));
                }
                catch (StationError err)
                {
                    code = err.Code;
                }
                Check((c.Allowed ? null : "station_host_allow") == code,
                    c.Host + " against " + c.Url + ": " + code);
            }
        });

        TestCase("transport: manual redirects ride the sent copy under a hosts policy", () =>
        {
            Station st = MemoryStation(Map("TEST_PLUG_APIKEY", "k"), Map(
                "test-plug", Map("policy", Map("hosts", Vals("api.good.example")))));
            Bind(st, new object(), st.Options(Map()));
            var fetchdef = Map("headers", Map());
            var sent = new List<object>();
            st.Transport("test-plug", "http://api.good.example/x",
                fetchdef, true, null, (url, def) =>
                {
                    sent.Add(def.GetValueOrDefault("redirect"));
                    return Map("status", 200);
                });
            Check("manual".Equals(sent[0]), "redirect: manual on the sent copy");
            Check(!fetchdef.ContainsKey("redirect"), "caller's fetchdef untouched");
        });

        TestCase("transport: require-proxy fails closed on the operation path", () =>
        {
            var st = new Station(Map("config", null, "proxy", "require"));
            try
            {
                st.Transport("any", "http://localhost:1/x", Map(), true, null,
                    (url, def) => Map("status", 200));
                Check(false, "require must fail traffic");
            }
            catch (StationError err)
            {
                Check("station_no_proxy" == err.Code, "no proxy code");
            }
        });

        DeclarativeCases();
        PluginCases();
        AttachCases();
        BytesCases();
        AttachDaemonCases();

        Remove(suiteHome);
        Console.WriteLine("\n" + passcount + " passed, " + failcount + " failed"
            + (0 < skipcount ? ", " + skipcount + " skipped" : ""));

        return 0 == failcount ? 0 : 1;
    }
}

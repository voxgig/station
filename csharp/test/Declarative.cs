// The declarative front door (station design 6.2, 6.4, 8.7): the cases
// that need a constructor to call. The pure halves are the corpus's.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;

using Voxgig.Station;

internal static partial class Program
{
    private const string EmptyStore = "{ \"kind\": \"memory\", \"values\": {} }";
    private const string OneValue = "sk-one-value";
    private const string OneStore = "{ \"kind\": \"memory\", \"values\": "
        + "{ \"STATIONTEST_ONE_APIKEY\": \"" + OneValue + "\" } }";

    // A station over one profile: `extra` is the rest of the profile, as
    // JSON text.
    private static Station ProfileStation(string extra, string provider = EmptyStore)
    {
        return ConfigStation("{ \"station\": 1, \"profiles\": { \"default\": "
            + "{ \"secrets\": { \"providers\": [ " + provider + " ] }" + extra + " } } }");
    }

    private static Station ConfigStation(string text)
    {
        return new Station(Map("config", Profile.ParseConfig(text), "proxy", "off"));
    }

    // One entry of options.feature, read as a generated SDK reads it: from
    // sdkgen's ordered list by name, or from a map by key.
    private static Dictionary<string, object> FeatureEntryOf(object feature, string name)
    {
        if (feature is IList<object> list)
        {
            foreach (object item in list)
            {
                if (name.Equals(Descriptor.GetProp(item, "name")))
                {
                    return Descriptor.AsMap(item);
                }
            }
            return null;
        }
        return Descriptor.GetProp(feature, name) is IDictionary<string, object>
            ? Descriptor.AsMap(Descriptor.GetProp(feature, name))
            : null;
    }

    // A generated client, standing in: it keeps the options it was built
    // with, and its features in the order options.feature lists them.
    private sealed class FrontClient
    {
        public readonly Dictionary<string, object> Options;
        public readonly List<string> FeatureNames = new List<string>();

        public FrontClient(Dictionary<string, object> options)
        {
            Options = options;
            if (options.GetValueOrDefault("feature") is IList<object> list)
            {
                foreach (object item in list)
                {
                    if (Descriptor.GetProp(item, "name") is string name)
                    {
                        FeatureNames.Add(name);
                    }
                }
            }
        }

        public Dictionary<string, object> FeatureOf(string name)
        {
            return FeatureEntryOf(Options.GetValueOrDefault("feature"), name);
        }
    }

    // A generated package's constructor, as station calls it. It binds
    // with the station entry station built, which is where the instance
    // name rides (design 7.5), as the generated StationFeature does.
    private static Factory FakeFactory(Dictionary<string, object> config = null)
    {
        Dictionary<string, object> cfg = config ?? SdkConfig("Taskpad", "taskpad");
        return new Factory(cfg, options =>
        {
            var client = new FrontClient(options);
            Dictionary<string, object> entry =
                FeatureEntryOf(options.GetValueOrDefault("feature"), "station");
            if (!(entry?.GetValueOrDefault("station") is Station.Handle))
            {
                throw new StationError("station_no_plugin", "the options carry no station");
            }
            Station.From(entry).FeatureBinding(client, client.FeatureNames, null, cfg, options, entry);
            return client;
        });
    }

    private static string Join(IEnumerable<object> rows, string key = "name")
    {
        return string.Join(",", rows.Select(row => Descriptor.GetProp(row, key)));
    }

    private static string SortedNames(IEnumerable<object> rows)
    {
        var names = rows.Select(row => Convert.ToString(Descriptor.GetProp(row, "name"),
            CultureInfo.InvariantCulture)).ToList();
        names.Sort(StringComparer.Ordinal);
        return string.Join(",", names);
    }

    private static string Strings(object val)
    {
        return val is IEnumerable<object> list ? string.Join(",", list) : "";
    }

    private static double Num(object val)
    {
        return null == val ? double.NaN : Convert.ToDouble(val, CultureInfo.InvariantCulture);
    }

    private static object Dig(object val, params string[] keys)
    {
        foreach (string key in keys)
        {
            val = Descriptor.GetProp(val, key);
        }
        return val;
    }

    // The code and message of what `body` throws; ("", "") when it returns.
    private static string[] Failure(Func<object> body)
    {
        try
        {
            body();
            return new[] { "", "" };
        }
        catch (StationError err)
        {
            return new[] { err.Code, err.Message };
        }
    }

    private static List<string> Warnings(IEnumerable<Dictionary<string, object>> events)
    {
        var out_ = new List<string>();
        foreach (var ev in events)
        {
            if (Descriptor.GetProp(ev.GetValueOrDefault("meta"), "warn") is string warn)
            {
                out_.Add(warn);
            }
        }
        return out_;
    }

    // An imperative binding, as an SDK constructed with st.Options() makes.
    private static void BindAs(Station st, string name, Dictionary<string, object> extra)
    {
        var options = st.Options(name, extra);
        st.FeatureBinding(new object(), new List<string> { "station" }, null,
            SdkConfig("Taskpad", "taskpad"), options,
            FeatureEntryOf(options["feature"], "station"));
    }

    // Each case starts and ends with no ambient station and no factories.
    private static void Front(string name, Action body)
    {
        TestCase("front door: " + name, () =>
        {
            Station.Reset();
            Station.ResetFactories();
            try
            {
                body();
            }
            finally
            {
                Station.Reset();
                Station.ResetFactories();
            }
        });
    }

    private static void DeclarativeCases()
    {
        Front("provide is idempotent and conflicts loudly", () =>
        {
            Factory factory = FakeFactory();
            FactoryEntry first = Station.Provide("taskpad", factory);
            Check(ReferenceEquals(first, Station.Provide("taskpad", factory)), "one entry, not two");
            Check("taskpad" == string.Join(",", Station.Provided()), "provided");
            Check(ReferenceEquals(first, Station.FactoryFor("taskpad")), "factoryFor");

            // Normalized at provide time, so Check() reads the feature
            // schema with nothing constructed.
            Check("taskpad".Equals(first.Descriptor["slug"]), "descriptor slug");

            Check("station_factory_conflict" == Failure(
                () => Station.Provide("taskpad", FakeFactory()))[0], "another factory");

            // One constructor with another config, or one config with
            // another constructor, is another build of the SDK.
            Func<Dictionary<string, object>, object> construct = options => options;
            Dictionary<string, object> config = SdkConfig("Pad", "pad");
            Station.Provide("pad", new Factory(config, construct));
            Check("station_factory_conflict" == Failure(() => Station.Provide("pad",
                new Factory(SdkConfig("Pad", "pad"), construct)))[0], "another config");
            Check("station_factory_conflict" == Failure(() => Station.Provide("pad",
                new Factory(config, options => new object())))[0], "another constructor");
            Check("pad,taskpad" == string.Join(",", Station.Provided()), "sorted");
        });

        TestCase("order: an entry that is not a map is active unless it is false", () =>
        {
            List<Feature.Ordered> ordered = Feature.ResolveOrder(
                Map("a", null, "b", true, "c", false));
            Check("a,b" == string.Join(",", ordered.Select(o => o.Name)),
                "null and true are active");
        });

        // A tie goes to the feature declared first: the map's own order,
        // which a parsed config keeps as the document's.
        TestCase("order: a tie goes to the feature declared first", () =>
        {
            Check("zeta,alpha" == string.Join(",", Feature.ResolveOrder(
                Map("zeta", Map(), "alpha", Map())).Select(o => o.Name)), "insertion order");
            Check("zeta,alpha" == string.Join(",", Feature.ResolveOrder(
                Profile.ParseConfig("{ \"zeta\": {}, \"alpha\": {} }")).Select(o => o.Name)),
                "document order");
        });

        Front("the declared order reaches the constructor as init order", () =>
        {
            Dictionary<string, object> config = SdkConfig("Taskpad", "taskpad");
            config["feature"] = Map("ratelimit", Map(), "retry", Map(), "test", Map());
            Station.Provide("taskpad", FakeFactory(config));
            Station st = ProfileStation(", \"sdk\": { \"taskpad\": { \"feature\": { \"retry\": "
                + "{ \"retries\": 2 }, \"ratelimit\": { \"order\": { \"before\": \"retry\" } } } } }");

            // ratelimit outside retry, so retry initialises first.
            var built = (FrontClient)st.Sdk("taskpad");
            Check("station,retry,ratelimit" == string.Join(",", built.FeatureNames),
                "init order: " + string.Join(",", built.FeatureNames));

            var tuned = (FrontClient)st.Create("taskpad", Profile.ParseConfig(
                "{ \"feature\": { \"retry\": { \"retries\": 5 }, \"test\": {} } }"));
            Check("test,station,retry,ratelimit" == string.Join(",", tuned.FeatureNames),
                "a per-call feature joins the order: " + string.Join(",", tuned.FeatureNames));
            Check(5 == Num(tuned.FeatureOf("retry")["retries"]), "the per-call option wins");
            Check(true.Equals(tuned.FeatureOf("retry")["active"]), "merged entries stay active");

            var listed = (FrontClient)st.Create("taskpad", Profile.ParseConfig(
                "{ \"feature\": [{ \"name\": \"retry\", \"retries\": 7 }] }"));
            Check(7 == Num(listed.FeatureOf("retry")["retries"]), "the list form is read too");
        });

        Front("a per-call station entry rides on station's own", () =>
        {
            Dictionary<string, object> config = SdkConfig("Taskpad", "taskpad");
            config["feature"] = Map("retry", Map(), "test", Map());
            Station.Provide("taskpad", FakeFactory(config));
            Station st = ProfileStation(", \"sdk\": { \"taskpad\": {} }");

            var built = (FrontClient)st.Create("taskpad", Profile.ParseConfig(
                "{ \"feature\": { \"test\": {}, \"station\": { \"trace\": true, \"active\": false },"
                + " \"retry\": { \"retries\": 3 } } }"));
            Dictionary<string, object> own = built.FeatureOf("station");
            Check(true.Equals(own["trace"]), "the per-call field is kept");
            Check(true.Equals(own["active"]), "no per-call entry switches station off");
            Check(own["station"] is Station.Handle && ReferenceEquals(st, Station.From(own)),
                "station's own fields are set");
            Check("taskpad$1".Equals(own["instance"]), "the instance is the tag");
            Check("test,station,retry" == string.Join(",", built.FeatureNames),
                "station keeps its pinned place: " + string.Join(",", built.FeatureNames));
            Check(3 == Num(built.FeatureOf("retry")["retries"]), "the rest of the call is merged");

            var cached = (FrontClient)st.Sdk("taskpad");
            Check(!cached.FeatureOf("station").ContainsKey("trace"), "the entry stays with its call");
        });

        Front("close warns of what no instance used", () =>
        {
            Station.Provide("taskpad", FakeFactory());
            Station st = ProfileStation(", \"api\": { \"taskpad\": { \"base\": \"http://s\" }, "
                + "\"tsakpad\": { \"base\": \"http://t\" }, \"pets\": {}, \"billing\": {} }, "
                + "\"sdk\": { \"taskpad$eu\": {}, \"taskpad$us\": {}, \"taskpad$ca\": {}, "
                + "\"pets$off\": { \"active\": false } }");
            st.Sdk("taskpad$eu");
            st.Create("taskpad$ca");
            var billing = st.Options(Map());
            st.FeatureBinding(new object(), new List<string> { "station" }, null,
                SdkConfig("Billing", "billing"), billing,
                FeatureEntryOf(billing["feature"], "station"));

            int before = st.Events().Count;
            st.Close();
            string got = string.Join(" | ", Warnings(st.Events().Skip(before)));
            Check("declared instance \"taskpad$us\" was never built | "
                + "api block \"tsakpad\" is referenced by no instance" == got, got);
        });

        Front("sdk caches, create autotags, and the alias carries the block", () =>
        {
            Station.Provide("taskpad", FakeFactory());
            Station st = ProfileStation(", \"sdk\": { \"taskpad\": { \"base\": \"http://declared\", "
                + "\"secret\": \"declared.name\", \"policy\": { \"hosts\": [\"api.test\"] } } }");

            object one = st.Sdk("taskpad");
            Check(ReferenceEquals(one, st.Sdk("taskpad")), "Sdk() caches by name");

            // The registry is keyed by the INSTANCE.
            List<Dictionary<string, object>> plugins = st.Plugins();
            Check("taskpad" == Join(plugins), "registry: " + Join(plugins));
            Check("declared.name".Equals(plugins[0].GetValueOrDefault("secretname")), "declared secret");

            // Create() is UNCACHED and takes the lowest free integer tag.
            var extra = (FrontClient)st.Create("taskpad");
            Check(!ReferenceEquals(one, extra), "Create() is uncached");
            Check("taskpad,taskpad$1" == SortedNames(st.Plugins()), "autotagged: " + SortedNames(st.Plugins()));
            Check("http://declared".Equals(extra.Options.GetValueOrDefault("base")), "the declared base");
            st.Create("taskpad");
            Check("taskpad,taskpad$1,taskpad$2" == SortedNames(st.Plugins()), "the next free tag");
            Check("taskpad$eu" == st.DeclaredRef("taskpad$eu"), "a name no Create() tagged is itself");
            Check("taskpad" == st.DeclaredRef("taskpad$1"), "a tag names its declared instance");

            // The alias carries the block, not just the secret: its hosts
            // govern the tagged instance's transport.
            Dictionary<string, object> tagged = st.Plugins().Find(row => "taskpad$1".Equals(row["name"]));
            Check("declared.name".Equals(tagged.GetValueOrDefault("secretname")),
                "the derived name follows the DECLARED ref, not the assigned tag");
            Check("taskpad".Equals(tagged["api"]) && "taskpad".Equals(tagged["slug"]), "the api");
            string code = Failure(() => st.Transport("taskpad$1", "http://elsewhere.test/x",
                Map("method", "GET", "headers", Map()), true, null,
                (url, def) => Map("status", 200)))[0];
            Check("station_host_allow" == code, "the declared hosts policy reaches the tag: " + code);

            var overridden = (FrontClient)st.Create("taskpad", Map("base", "http://override"));
            Check("http://override".Equals(overridden.Options.GetValueOrDefault("base")),
                "per-call options win");

            // A tag a profile declares is never assigned to another client.
            Station reserved = ProfileStation(", \"sdk\": { \"taskpad\": {}, \"taskpad$1\": {} }");
            reserved.Create("taskpad");
            Check("taskpad$2" == Join(reserved.Plugins()), "a declared tag is reserved");
            Check(Descriptor.SecretnameDefault("taskpad").Equals(reserved.Plugins()[0]["secretname"]),
                "the default secret follows the declared ref");
            st.Close();
            reserved.Close();
        });

        // The api block is not the declared block: a tag reads the one its
        // declared instance reads, in options, transport and status alike.
        Front("a tag reads its declared block in options, transport and status", () =>
        {
            Station.Provide("taskpad", FakeFactory());
            Station st = ProfileStation(", \"api\": { \"taskpad\": { \"options\": { \"tier\": \"free\" } } },"
                + " \"sdk\": { \"taskpad\": { \"base\": \"http://declared\", \"options\": { \"region\": \"eu\" } } }",
                "{ \"kind\": \"memory\", \"values\": { \"TASKPAD_APIKEY\": \"sk-declared\" } }");

            var tagged = (FrontClient)st.Create("taskpad");
            Check("eu".Equals(tagged.Options.GetValueOrDefault("region")), "the declared options");
            Check(!tagged.Options.ContainsKey("tier"), "not the api block's options");

            Dictionary<string, object> again = st.Options("taskpad$1", Map());
            Check("http://declared".Equals(again.GetValueOrDefault("base"))
                && "eu".Equals(again.GetValueOrDefault("region")) && !again.ContainsKey("tier"),
                "options() for the tag reads the declared block");

            Dictionary<string, object> sent = null;
            st.Transport("taskpad$1", "http://api.test/x", Map("method", "GET", "headers",
                Map("authorization", "Bearer " + SecretBroker.PlaceholderFor("taskpad$1"))),
                true, null, (url, def) => { sent = def; return Map("status", 200); });
            Check("Bearer sk-declared".Equals(Dig(sent, "headers", "authorization")),
                "the transport's default secret name is the declared instance's");

            var rows = (List<Dictionary<string, object>>)st.Status()["plugins"];
            Check("taskpad$1" == Join(rows), "status names the instance: " + Join(rows));
            Check("taskpad" == Join(rows, "api") && "taskpad" == Join(rows, "slug"), "the api");
            st.Close();
        });

        Front("build refuses unknown, inactive and factoryless instances", () =>
        {
            Station st = ProfileStation(", \"sdk\": { \"taskpad\": {}, \"off\": { \"active\": false } }");

            string[] unknown = Failure(() => st.Sdk("nope"));
            Check("station_no_instance" == unknown[0], "unknown: " + unknown[0]);
            Check(unknown[1].Contains("declared: [off, taskpad]"), unknown[1]);
            Check("station_no_instance" == Failure(() => st.Create("nope"))[0], "create unknown");

            Check("station_instance_inactive" == Failure(() => st.Sdk("off"))[0], "inactive");

            // The message names the remedy this port offers, and says
            // plainly that `package` is not honoured here.
            string[] factoryless = Failure(() => st.Sdk("taskpad"));
            Check("station_no_factory" == factoryless[0], "factoryless: " + factoryless[0]);
            Check(factoryless[1].Contains("Station.Provide(\"taskpad\""), factoryless[1]);
            Check(factoryless[1].Contains("`package` is not honoured"), factoryless[1]);

            st.Close();
            Check("station_no_plugin" == Failure(() => st.Sdk("taskpad"))[0], "closed");
        });

        Front("a configured package warns once per api at open", () =>
        {
            Station st = ProfileStation(", \"api\": { \"taskpad\": { \"package\": \"Acme.Taskpad\" } }, "
                + "\"sdk\": { \"taskpad\": {}, \"taskpad$eu\": { \"package\": \"Acme.Taskpad\" }, "
                + "\"pad$x\": { \"package\": \"Acme.Pad\" } }");
            var warns = st.Events().Where(ev => Warnings(new[] { ev })
                .Any(w => w.Contains("`package` is not honoured"))).ToList();
            Check(2 == warns.Count, "one event per api, at open, once: " + warns.Count);
            Check("pad,taskpad" == string.Join(",", warns.Select(ev => ev["api"])), "the api is named");
            Check(Warnings(warns).All(w => w.Contains("must arrive by Station.Provide")),
                "the remedy is named");
        });

        Front("featuresOf merges levels and records provenance", () =>
        {
            Station st = ConfigStation("{ \"station\": 1, \"profiles\": { \"default\": {"
                + " \"feature\": { \"retry\": { \"max\": 1, \"wait\": 100 } },"
                + " \"api\": { \"taskpad\": { \"feature\": { \"retry\": { \"max\": 2 } } } },"
                + " \"sdk\": { \"taskpad$test\": { \"feature\": { \"retry\": { \"max\": 3 } } } } } } }");

            Dictionary<string, object> set = st.FeaturesOf("taskpad$test");
            Check(3 == Num(Dig(set, "merged", "retry", "max")), "merged max");
            Check(100 == Num(Dig(set, "merged", "retry", "wait")), "merged wait");
            Check("default.sdk".Equals(Dig(set, "from", "retry", "max")), "last writer wins");
            Check("default.feature".Equals(Dig(set, "from", "retry", "wait")), "wait provenance");

            // The implicit `station` row is for ordering only.
            Check("retry,station" == Strings(set["ordered"]), "ordered: " + Strings(set["ordered"]));
            Check(!Descriptor.AsMap(set["merged"]).ContainsKey("station"), "station is not merged");
        });

        Front("featuresOf takes the named profile over the default", () =>
        {
            var st = new Station(Map(
                "config", Profile.ParseConfig("{ \"station\": 1, \"profiles\": {"
                    + " \"default\": { \"feature\": { \"retry\": { \"max\": 1, \"wait\": 100 } } },"
                    + " \"eu\": { \"sdk\": { \"taskpad\": { \"feature\": { \"retry\": { \"max\": 4 } } } } } } }"),
                "profile", "eu",
                "proxy", "off"));
            Dictionary<string, object> set = st.FeaturesOf("taskpad");
            Check(4 == Num(Dig(set, "merged", "retry", "max")), "the overlay wins");
            Check(100 == Num(Dig(set, "merged", "retry", "wait")), "the base survives");
            Check("eu.sdk".Equals(Dig(set, "from", "retry", "max")), "overlay provenance");
            Check("default.feature".Equals(Dig(set, "from", "retry", "wait")), "base provenance");
        });

        Front("featuresOf composes the policy budget into ratelimit", () =>
        {
            Station st = ConfigStation("{ \"station\": 1, \"profiles\": { \"default\": { \"sdk\": { \"taskpad\": {"
                + " \"feature\": { \"ratelimit\": { \"spread\": true } },"
                + " \"policy\": { \"budget\": { \"rps\": 5, \"concurrency\": 2 } } } } } } }");

            Dictionary<string, object> set = st.FeaturesOf("taskpad");
            object ratelimit = Dig(set, "merged", "ratelimit");
            Check(true.Equals(Descriptor.GetProp(ratelimit, "active")), "active");
            Check(5 == Num(Descriptor.GetProp(ratelimit, "rate")), "rate from rps");
            Check(2 == Num(Descriptor.GetProp(ratelimit, "burst")), "burst from concurrency");
            Check(true.Equals(Descriptor.GetProp(ratelimit, "spread")), "other tuning keys survive");
            Check("policy.budget".Equals(Dig(set, "from", "ratelimit", "active")), "active provenance");
            Check("policy.budget".Equals(Dig(set, "from", "ratelimit", "rate")), "rate provenance");
            Check("policy.budget".Equals(Dig(set, "from", "ratelimit", "burst")), "burst provenance");
            Check("default.sdk".Equals(Dig(set, "from", "ratelimit", "spread")), "spread provenance");
            Check("ratelimit,station" == Strings(set["ordered"]), "ordered");
        });

        Front("featuresOf refuses an order that would move station", () =>
        {
            Dictionary<string, object> config = SdkConfig("Taskpad", "taskpad");
            config["feature"] = Map("late", Map(), "test", Map());
            Station.Provide("taskpad", FakeFactory(config));
            Station st = ProfileStation(", \"feature\": { \"late\": { \"order\": "
                + "{ \"after\": \"station\" } } }, \"sdk\": { \"taskpad\": {} }");

            string[] fail = Failure(() => st.FeaturesOf("taskpad"));
            Check("station_feature_order" == fail[0], "refused: " + fail[0]);
            Check(fail[1].Contains("pinned innermost"), "the pin is named: " + fail[1]);
            Check("station_feature_order" == Failure(() => st.Sdk("taskpad"))[0], "so is the build");

            Dictionary<string, object> res = st.Check();
            Check("" == Strings(res["ok"]), "nothing ok");
            Check("station_feature_order".Equals(Dig(((IList<object>)res["failed"])[0], "code")),
                "check reports it");
        });

        Front("build runs the feature check", () =>
        {
            Station.Provide("taskpad", FakeFactory());
            Station st = ProfileStation(
                ", \"sdk\": { \"taskpad\": { \"feature\": { \"nosuch\": { \"active\": true } } } }");
            string[] refused = Failure(() => st.Sdk("taskpad"));
            Check("station_feature_unknown" == refused[0], "refused: " + refused[0]);
            Check(refused[1].Contains("no feature \"nosuch\""), refused[1]);
            Check("station_feature_unknown" == Failure(() => st.Create("taskpad"))[0], "create too");
            Check(0 == st.Plugins().Count, "nothing was constructed");
        });

        Front("create holds the call's own order against station's pin", () =>
        {
            Dictionary<string, object> config = SdkConfig("Taskpad", "taskpad");
            config["feature"] = Profile.ParseConfig("{ \"ratelimit\": {}, \"retry\": {} }");
            Factory fake = FakeFactory(config);
            int built = 0;
            Station.Provide("taskpad", new Factory(config, options =>
            {
                built++;
                return fake.Construct(options);
            }));
            Station st = ProfileStation(", \"sdk\": { \"taskpad\": {} }");

            foreach (string feature in new[]
            {
                "{ \"retry\": { \"order\": { \"after\": \"station\" } } }",
                "[{ \"name\": \"ratelimit\", \"order\": { \"band\": 150 } }]",
            })
            {
                string[] refused = Failure(() => st.Create("taskpad",
                    Profile.ParseConfig("{ \"feature\": " + feature + " }")));
                Check("station_feature_order" == refused[0], feature + ": " + refused[0]);
            }
            Check(0 == built, "nothing was constructed: " + built);

            var kept = (FrontClient)st.Create("taskpad", Profile.ParseConfig(
                "{ \"feature\": [{ \"name\": \"retry\", \"active\": true },"
                + " { \"name\": \"ratelimit\", \"order\": { \"before\": \"station\" } }] }"));
            Check("station,ratelimit,retry" == string.Join(",", kept.FeatureNames),
                "a constraint that keeps the pin: " + string.Join(",", kept.FeatureNames));
        });

        Front("create checks the call's own features before constructing", () =>
        {
            Dictionary<string, object> config = SdkConfig("Taskpad", "taskpad");
            config["feature"] = Profile.ParseConfig("{ \"retry\": { \"options\": "
                + "{ \"max\": 3, \"wait\": 100 }, \"strict\": true }, \"test\": {} }");
            Factory fake = FakeFactory(config);
            int built = 0;
            Station.Provide("taskpad", new Factory(config, options =>
            {
                built++;
                return fake.Construct(options);
            }));
            Station st = ProfileStation(", \"sdk\": { \"taskpad\": {}, \"taskpad$t\": {} }");

            string[] unknown = Failure(() => st.Create("taskpad", Profile.ParseConfig(
                "{ \"feature\": { \"ratelimt\": { \"active\": true } } }")));
            Check("station_feature_unknown" == unknown[0], "an unknown per-call feature: " + unknown[0]);
            Check(unknown[1].Contains("no feature \"ratelimt\""), unknown[1]);

            string[] option = Failure(() => st.Create("taskpad$t", Profile.ParseConfig(
                "{ \"feature\": [{ \"name\": \"retry\", \"retires\": 5 }] }")));
            Check("station_feature_option" == option[0], "an unknown per-call option: " + option[0]);
            Check(option[1].Contains("no option \"retires\""), option[1]);
            Check(0 == built, "nothing was constructed: " + built);

            // Station's own entry is station's to place, so an SDK that
            // declares no station feature still takes one per call.
            var made = (FrontClient)st.Create("taskpad", Profile.ParseConfig(
                "{ \"feature\": { \"station\": { \"active\": true }, \"retry\": { \"max\": 5 } } }"));
            Check(1 == built, "the checked call builds: " + built);
            Check(5 == Num(made.FeatureOf("retry")["max"]), "the per-call option reaches the SDK");
        });

        Front("featuresOf answers an auto-tagged client from its declaration", () =>
        {
            Dictionary<string, object> config = SdkConfig("Taskpad", "taskpad");
            config["feature"] = Profile.ParseConfig("{ \"retry\": {}, \"test\": {} }");
            Station.Provide("taskpad", FakeFactory(config));
            Station st = ProfileStation(", \"api\": { \"taskpad\": { \"feature\": { \"retry\": "
                + "{ \"active\": true, \"max\": 1 } } } }, \"sdk\": { \"taskpad$eu\": "
                + "{ \"feature\": { \"retry\": { \"max\": 4 } } } }");

            var made = (FrontClient)st.Create("taskpad$eu");
            string tag = Convert.ToString(made.FeatureOf("station")["instance"], CultureInfo.InvariantCulture);
            Check("taskpad$1" == tag, "the tag: " + tag);
            Check(4 == Num(made.FeatureOf("retry")["max"]), "built from its declaration");
            Check("taskpad$eu" == st.DeclaredRef(tag), "the tag names its declaration");

            Dictionary<string, object> set = st.FeaturesOf(tag);
            Check(4 == Num(Dig(set, "merged", "retry", "max")),
                "the tag answers from the block it was built from");
            Check("default.sdk".Equals(Dig(set, "from", "retry", "max")), "max provenance");
            Check("default.api".Equals(Dig(set, "from", "retry", "active")), "active provenance");
        });

        Front("instances reports the declared, and check constructs the active", () =>
        {
            Station.Provide("taskpad", FakeFactory());
            Station st = ProfileStation(", \"sdk\": { \"taskpad\": {}, \"taskpad$off\": { \"active\": false } }");

            List<object> rows = st.Instances();
            Check("taskpad,taskpad$off" == Join(rows), "one row per DECLARED instance");
            Check(true.Equals(Dig(rows[0], "active")), "active");
            Check(false.Equals(Dig(rows[0], "live")), "declared, not yet live");
            Check("none".Equals(Dig(rows[0], "rung")), "no rung before a build");
            Check("taskpad".Equals(Dig(rows[1], "api")), "the api");
            Check(false.Equals(Dig(rows[1], "active")), "`active: false` is visible");
            Check(false.Equals(Dig(rows[1], "block", "active")), "the block as declared");

            Dictionary<string, object> result = st.Check();
            Check("taskpad" == Strings(result["ok"]), "ok: " + Strings(result["ok"]));
            Check(0 == ((List<object>)result["failed"]).Count, "no failures");
            Check(true.Equals(Dig(st.Instances()[0], "live")), "Check() constructed it");
            Check("R1".Equals(Dig(st.Instances()[0], "rung")), "rung");
            Check(ReferenceEquals(st.Sdk("taskpad"), st.Sdk("taskpad")), "and cached it");
        });

        Front("check turns a deferred failure into one report", () =>
        {
            Station st = ProfileStation(", \"sdk\": { \"taskpad\": {} }");
            Dictionary<string, object> result = st.Check();
            Check("" == Strings(result["ok"]), "none ok");
            var failed = (List<object>)result["failed"];
            Check(1 == failed.Count, "one failure");
            Check("taskpad".Equals(Dig(failed[0], "name")), "named");
            Check("station_no_factory".Equals(Dig(failed[0], "code")), "code");
            Check(Convert.ToString(Dig(failed[0], "message")).Contains("no factory for api"), "message");
        });

        Front("check reports a feature fault without constructing", () =>
        {
            Station.Provide("taskpad", FakeFactory());
            Station st = ProfileStation(
                ", \"sdk\": { \"taskpad\": { \"feature\": { \"nosuch\": { \"active\": true } } } }");
            var failed = (List<object>)st.Check()["failed"];
            Check("station_feature_unknown".Equals(Dig(failed[0], "code")), "code");
            Check(Convert.ToString(Dig(failed[0], "message")).Contains("no feature \"nosuch\""), "message");
            Check(0 == st.Plugins().Count, "nothing was constructed");
        });

        Front("check reports an exception a constructor raises", () =>
        {
            Station.Provide("taskpad", new Factory(SdkConfig("Taskpad", "taskpad"),
                options => throw new InvalidOperationException("constructor boom")));
            Station st = ProfileStation(", \"sdk\": { \"taskpad\": {} }");
            var failed = (List<object>)st.Check()["failed"];
            Check(1 == failed.Count, "one failure");
            Check(!Descriptor.AsMap(failed[0]).ContainsKey("code"), "no code to report");
            Check("constructor boom".Equals(Dig(failed[0], "message")), "the message");
        });

        Front("warm resolves declared names and misses the rest", () =>
        {
            const string blocks = ", \"api\": { \"taskpad\": { \"secret\": \"stationtest_one.apikey\" } },"
                + " \"sdk\": { \"taskpad\": {}, \"taskpad$eu\": {}, \"taskpad$off\": { \"active\": false } }";
            Station cold = ProfileStation(blocks);
            Check("taskpad,taskpad$eu" == Strings(cold.Warm()["missed"]), "unresolved");

            Station st = ProfileStation(blocks, OneStore);
            Check("[" + OneValue + "]" == st.Redact("[" + OneValue + "]"), "nothing held before warm");

            Dictionary<string, object> warm = st.Warm();
            Check("taskpad,taskpad$eu" == Strings(warm["warmed"]), "warmed: " + Strings(warm["warmed"]));
            Check("" == Strings(warm["missed"]), "none missed");
            Check("[" + OneValue + "]" != st.Redact("[" + OneValue + "]"), "warm resolved into the broker");

            // An explicit name is an explicit request, inactive included.
            Check("taskpad$off" == Strings(st.Warm(new List<string> { "taskpad$off" })["warmed"]), "explicit");

            // A name nobody declared is a miss, not a lookup.
            Dictionary<string, object> undeclared = st.Warm(new List<string> { "taskpad$prodd" });
            Check("" == Strings(undeclared["warmed"]), "not warmed");
            Check("taskpad$prodd" == Strings(undeclared["missed"]), "missed");
        });

        Front("warm asks for the first name a list of secret names writes", () =>
        {
            const string blocks = ", \"api\": { \"stripe\": { \"secret\": [\"shared.key\", \"shared.pass\"] } },"
                + " \"sdk\": { \"stripe$a\": {}, \"stripe$b\": { \"secret\": [] } }";
            Station first = ProfileStation(blocks, "{ \"kind\": \"memory\", \"values\": "
                + "{ \"SHARED_KEY\": \"k\", \"STRIPE_B_APIKEY\": \"b\" } }");
            Check("stripe$a,stripe$b" == Strings(first.Warm()["warmed"]), "the first names warm both");
            Station second = ProfileStation(blocks, "{ \"kind\": \"memory\", \"values\": "
                + "{ \"SHARED_PASS\": \"p\", \"STRIPE_B_SECRET\": \"s\" } }");
            Check("stripe$a,stripe$b" == Strings(second.Warm()["missed"]), "the second names warm neither");
        });

        Front("warm reports its names in code-unit order", () =>
        {
            Station st = ProfileStation(", \"api\": { \"taskpad\": { \"secret\": \"stationtest_one.apikey\" } },"
                + " \"sdk\": { \"taskpad\": {}, \"taskpad$eu\": {} }", OneStore);
            Dictionary<string, object> warm = st.Warm(
                new List<string> { "taskpad$eu", "zeta", "Zeta", "taskpad", "alpha" });
            Check("taskpad,taskpad$eu" == Strings(warm["warmed"]), "warmed: " + Strings(warm["warmed"]));
            Check("Zeta,alpha,zeta" == Strings(warm["missed"]), "missed: " + Strings(warm["missed"]));
        });

        // A hoisted credential answers for its own instance alone, so the
        // instance sharing its secret name warms only off the store.
        Front("warm answers a hoisted credential for its own instance alone", () =>
        {
            const string blocks = ", \"api\": { \"taskpad\": { \"secret\": \"stationtest_one.apikey\" } },"
                + " \"sdk\": { \"taskpad$a\": {}, \"taskpad$b\": {} }";
            Func<List<string>, string, Dictionary<string, object>> warm = (names, provider) =>
            {
                Station st = ProfileStation(blocks, provider);
                BindAs(st, "taskpad$a", Map("apikey", "sk-resident-a"));
                return st.Warm(names);
            };

            foreach (var names in new[] {
                new List<string> { "taskpad$a", "taskpad$b" },
                new List<string> { "taskpad$b", "taskpad$a" } })
            {
                Dictionary<string, object> out_ = warm(names, EmptyStore);
                string order = string.Join(",", names);
                Check("taskpad$a" == Strings(out_["warmed"]), order + ": the hoisted instance alone");
                Check("taskpad$b" == Strings(out_["missed"]), order + ": the other misses");
            }
            Check("taskpad$a,taskpad$b" == Strings(warm(new List<string> { "taskpad$a", "taskpad$b" },
                OneStore)["warmed"]), "the store warms the other");
        });

        Front("every instance sharing a secret reads the one value", () =>
        {
            const string envkey = "STATIONTEST_CS_SHARED_APIKEY";
            Station.Provide("taskpad", FakeFactory());
            Station st;
            Environment.SetEnvironmentVariable(envkey, "sk-shared-cs");
            try
            {
                st = ProfileStation(", \"api\": { \"taskpad\": { \"secret\": \"stationtest_cs_shared.apikey\" } },"
                    + " \"sdk\": { \"taskpad\": {}, \"taskpad$eu\": {} }", "{ \"kind\": \"env\" }");
                Check("taskpad,taskpad$eu" == Strings(st.Warm()["warmed"]), "warmed together");
            }
            finally
            {
                Environment.SetEnvironmentVariable(envkey, null);
            }

            foreach (string name in new[] { "taskpad", "taskpad$eu" })
            {
                st.Sdk(name);
                object sent = null;
                st.Transport(name, "http://localhost:8000/api/todo",
                    Map("method", "GET", "headers", Map("authorization", SecretBroker.PlaceholderFor(name))),
                    true, null, (url, def) =>
                    {
                        sent = Dig(def, "headers", "authorization");
                        return Map("status", 200);
                    });
                Check("sk-shared-cs".Equals(sent), name + " sends the value warm read");
            }
        });

        Front("the features view narrows rows to the named feature", () =>
        {
            Station st = ConfigStation("{ \"station\": 1, \"profiles\": { \"default\": { \"sdk\": {"
                + " \"pad\": { \"feature\": { \"debug\": { \"level\": 2 }, \"retry\": {} } },"
                + " \"pad$eu\": { \"feature\": { \"retry\": {} } },"
                + " \"other\": { \"feature\": { \"debug\": { \"level\": 9 } } } } } } }");

            Check(3 == st.Features().Count, "one row per declared instance");

            // The string shorthand is loose: this instance or this api.
            Check("pad,pad$eu" == Join(st.Features("pad"), "instance"), "loose");
            Check("pad$eu" == Join(st.Features("pad$eu"), "instance"), "loose by name");

            List<object> rows = st.Features(Map("feature", "debug"));
            Check("other,pad" == Join(rows, "instance"), "rows narrowed: " + Join(rows, "instance"));
            Check("debug" == Strings(Dig(rows[1], "ordered")), "ordered narrowed");
            Check(!Descriptor.AsMap(Dig(rows[1], "merged")).ContainsKey("retry"),
                "the row is narrowed to the feature");
            Check(2 == Num(Dig(rows[1], "merged", "debug", "level")), "the effective option");
            Check("default.sdk".Equals(Dig(rows[1], "from", "debug", "level")), "provenance");

            Check("pad,pad$eu" == Join(st.Features(Map("api", "pad")), "instance"), "by api");
            Check("pad$eu" == Join(st.Features(Map("instance", "pad$eu")), "instance"), "by instance");
            Check("pad,pad$eu" == Join(st.Features(Map("instance", "pad")), "instance"),
                "an instance filter matches an api too");
            Check("" == Join(st.Features(Map("instance", "pad", "api", "other")), "instance"),
                "both filters apply");
        });

        Front("the block prefers the declared instance over the api", () =>
        {
            Station st = ConfigStation("{ \"station\": 1, \"profiles\": { \"default\": {"
                + " \"api\": { \"pad\": { \"base\": \"http://api\", \"policy\": { \"hosts\": [\"wide.test\"] } } },"
                + " \"sdk\": { \"pad$eu\": { \"policy\": { \"hosts\": [\"eu.test\"] } } } } } }");

            Func<string, string[]> send = name => Failure(() => st.Transport(name, "http://wide.test/x",
                Map("method", "GET", "headers", Map()), true, null, (url, def) => Map("status", 200)));

            Check("http://api".Equals(st.Options("pad$eu", null)["base"]),
                "the declared instance keeps the api base");
            Check("station_host_allow" == send("pad$eu")[0],
                "the instance policy replaces the api policy");

            // Never declared: an imperative instance still gets the api block.
            Check("http://api".Equals(st.Options("pad$adhoc", null)["base"]),
                "an undeclared tag gets the api base");
            Check("" == send("pad$adhoc")[0], "the api policy admits it");
        });

        Front("validation runs at open, and a failed open leaves no ambient", () =>
        {
            Dictionary<string, object> bad = Profile.ParseConfig("{ \"station\": 1, \"profiles\": "
                + "{ \"default\": { \"sdk\": { \"pad\": { \"secrets\": \"x\" } } } } }");
            Check("station_config_invalid" == Failure(
                () => new Station(Map("config", bad, "proxy", "off")))[0], "refused at construction");
            Check("station_config_invalid" == Failure(
                () => Station.Open(Map("config", bad, "proxy", "off")))[0], "refused at open");
            Check(null == Station.Current(), "no ambient after a failed open");

            // The shape is cloned per call: the same refusal twice, and a
            // valid config between them still passes.
            string first = Failure(() => new Station(Map("config", bad, "proxy", "off")))[1];
            ProfileStation(", \"sdk\": { \"pad\": {} }").Close();
            string again = Failure(() => new Station(Map("config", bad, "proxy", "off")))[1];
            Check(first == again, "the same refusal: " + again);
        });

        TestCase("shape: the embedded mirror is spec/config-shape.json, byte for byte", () =>
        {
            byte[] want = File.ReadAllBytes(SpecFile("config-shape.json"));
            using (Stream stream = typeof(Station).Assembly.GetManifestResourceStream("config-shape.json"))
            {
                Check(null != stream, "the mirror is embedded");
                var got = new MemoryStream();
                stream.CopyTo(got);
                Check(want.SequenceEqual(got.ToArray()), "run make sync-shape");
            }
        });
    }
}

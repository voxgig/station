// The three pieces station takes from voxgig/plugin: the ref grammar, the
// feature order and the option ladder. The first five cases are the ones
// java/test/StationTest.java ports from go; the rest are this port's own.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;

using Voxgig.Sekreto;
using Voxgig.Station;

internal static partial class Program
{
    // A value no JSON document holds, with a method a copy would lose.
    private sealed class Greeter
    {
        private readonly string name;

        public Greeter(string name)
        {
            this.name = name;
        }

        public string Hello()
        {
            return "hi " + name;
        }
    }

    private static string OrderOf(Dictionary<string, object> merged)
    {
        return string.Join(",", Feature.ResolveOrder(merged).Select(o => o.Name));
    }

    // Plugin's own map: the one kind of map its C# port reads into.
    private static SortedDictionary<string, object> PluginMap(params object[] pairs)
    {
        return new SortedDictionary<string, object>(Map(pairs), StringComparer.Ordinal);
    }

    // Whether a shape node admits a map: `$MAP`, a nested spec, or a `$NOF`
    // with such an alternative.
    private static bool Mapish(object node)
    {
        if (node is string text)
        {
            return "`$MAP`" == text;
        }
        if (node is IDictionary<string, object>)
        {
            return true;
        }
        return node is IList<object> alts && 2 < alts.Count && "`$NOF`".Equals(alts[0])
            && alts.Skip(2).Any(Mapish);
    }

    // The block keys the config shape lets hold a map, sorted.
    private static List<string> MapKeys(string level)
    {
        object shape = Json.Parse(File.ReadAllText(SpecFile("config-shape.json")));
        Dictionary<string, object> block =
            Descriptor.AsMap(Dig(shape, "profiles", "`$CHILD`", level, "`$CHILD`"));
        Check(0 < block.Count, "the shape has a block under " + level);
        var keys = block.Where(e => Mapish(e.Value)).Select(e => e.Key).ToList();
        keys.Sort(StringComparer.Ordinal);
        return keys;
    }

    private static void PluginCases()
    {
        TestCase("plugin: a name outside the ref grammar orders like any other", () =>
        {
            Eq(OrderOf(Map(
                "two words", Map("order", Map("after", "Cache!")),
                "Cache!", Map(),
                "retry", Map("order", Map("before", "two words")))),
                "Cache!,retry,two words", "names that are no ref");

            // A constraint names a feature, and plugin would match a ref's
            // name part too.
            Eq(OrderOf(Map(
                "cache$eu", Map(),
                "log", Map("order", Map("before", "cache")),
                "cache", Map())),
                "cache$eu,log,cache", "a constraint keeps to the feature it names");

            Eq(Failure(() => Feature.ResolveOrder(Map(
                "x y", Map("order", Map("after", "z!")),
                "z!", Map("order", Map("after", "x y")))))[1],
                "station_feature_order: feature ordering constraints form a cycle among [x y, z!]",
                "a cycle in station's terms");
        });

        TestCase("plugin: a band orders by its value and keeps it", () =>
        {
            // Every number type a config can hold: JSON's double, and the
            // int, long and decimal of a config built in code.
            List<Feature.Ordered> rows = Feature.ResolveOrder(Map(
                "far", Map("order", Map("band", 1e12)),
                "test", Map(),
                "station", Map(),
                "whole", Map("order", Map("band", 7)),
                "retry", Map("order", Map("band", 0.5)),
                "late", Map("order", Map("band", 0.1 + 0.2)),
                "money", Map("order", Map("band", 2.5m)),
                "soon", Map("order", Map("band", 0.3)),
                "cache", Map("order", Map("band", -3L)),
                "log", Map(),
                "flat", Map("order", Map("band", 0.0)),
                "minus", Map("order", Map("band", -0.0)),
                "trace", Map()));
            Eq(string.Join(" ", rows.Select(o => o.Name + ":"
                + o.Band.ToString("R", CultureInfo.InvariantCulture))),
                "cache:-3 log:0 flat:0 minus:-0 trace:0 soon:0.3 late:0.30000000000000004 "
                + "retry:0.5 money:2.5 whole:7 station:100 test:200 far:1000000000000",
                "bands that are no integer, and two zeros that are one band");
        });

        TestCase("plugin: a feature freed late takes its declared place", () =>
        {
            // `first` waits for `early`, then goes ahead of `second`,
            // declared after it.
            Eq(OrderOf(Map(
                "first", Map("order", Map("after", "early")),
                "second", Map(),
                "early", Map("order", Map("band", -1)))),
                "early,first,second", "by its place, not by when it came free");

            var twelve = new Dictionary<string, object>();
            for (int i = 0; i < 12; i++)
            {
                twelve["n" + i.ToString(CultureInfo.InvariantCulture)] = Map();
            }
            Eq(OrderOf(twelve), string.Join(",", twelve.Keys), "the eleventh stays behind the third");
        });

        TestCase("plugin: a code-supplied block hands the SDK its values as given", () =>
        {
            Station.Reset();
            Station.ResetFactories();
            try
            {
                Station.Provide("taskpad", FakeFactory());
                var agent = new Greeter("live");
                var calls = new List<int>();
                Action count = () => calls.Add(1);
                Dictionary<string, object> nested = Map("agent", agent);
                List<object> hosts = Vals("a.test");
                var st = new Station(Map("profile", "live", "proxy", "off", "config", Map(
                    "station", 1, "profiles", Map(
                        "default", Map(
                            "secrets", Map("providers", Vals(Map("kind", "memory", "values", Map()))),
                            "api", Map("taskpad", Map("options", Map("agent", new Greeter("base"))))),
                        "live", Map("sdk", Map("taskpad", Map("options", Map(
                            "agent", agent,
                            "count", count,
                            "nested", nested,
                            "hosts", hosts,
                            "big", 9007199254740993L))))))));
                Dictionary<string, object> options = ((FrontClient)st.Sdk("taskpad")).Options;
                Check(ReferenceEquals(agent, options["agent"]), "the object itself");
                Eq(((Greeter)options["agent"]).Hello(), "hi live", "with its methods");
                ((Action)options["count"])();
                Eq(calls.Count, 1, "the function itself");

                // Station's maps are no map of plugin's, so it copies none.
                Check(ReferenceEquals(nested, options["nested"]), "the nested map itself");
                Check(ReferenceEquals(hosts, options["hosts"]), "the list itself");
                Check(9007199254740993L.Equals(options["big"]), "a long past 2^53, still a long");
                st.Close();
            }
            finally
            {
                Station.Reset();
                Station.ResetFactories();
            }
        });

        TestCase("plugin: a profile resolved without validation refuses a key no ref can be", () =>
        {
            foreach (string[] one in new[] { new[] { "sdk", "bad key" }, new[] { "api", "a b" } })
            {
                string refusal = Failure(() => Profile.ResolveProfile(Map("station", 1, "profiles",
                    Map("default", Map(one[0], Map(one[1], Map())))), "default"))[1];
                Check(refusal.StartsWith("station_instance_api: profile \"default\" " + one[0]
                    + " \"" + one[1] + "\"", StringComparison.Ordinal),
                    "refused as station: " + refusal);
            }
        });

        TestCase("plugin: every map-valued block key replaces, and only those", () =>
        {
            // Plugin merges a map deeply unless the shape says otherwise, so
            // a map-valued key missing here would widen an overlay silently.
            foreach (string level in new[] { "api", "sdk" })
            {
                Eq(string.Join(",", Profile.BLOCK_SHAPE.Keys), string.Join(",", MapKeys(level)),
                    "the block shape's keys, against the " + level + " block's");
            }
            foreach (KeyValuePair<string, object> e in Profile.BLOCK_SHAPE)
            {
                Eq(Descriptor.CanonicalSerialize(e.Value), "{\"$MERGE\":\"replace\"}", e.Key);
            }
        });

        // A config built in code may hold plugin's own kind of map, and that
        // one plugin does read into.
        TestCase("plugin: a block key given as plugin's own map still replaces whole", () =>
        {
            foreach (string key in MapKeys("sdk"))
            {
                Dictionary<string, object> profile = Profile.ResolveProfile(Map(
                    "station", 1, "profiles", Map(
                        "default", Map(
                            "api", Map("pad", Map(key, PluginMap("a", 1, "b", 2))),
                            "sdk", Map("pad", Map())),
                        "live", Map("api", Map("pad", Map(key, PluginMap("b", 3)))))), "live");
                Eq(Descriptor.CanonicalSerialize(Dig(profile, "sdk", "pad", key)), "{\"b\":3}",
                    key + " of the instance");
                Eq(Descriptor.CanonicalSerialize(Dig(profile, "api", "pad", key)), "{\"b\":3}",
                    key + " of the api report");
            }
        });

        TestCase("plugin: a block that is no map is skipped", () =>
        {
            Dictionary<string, object> profile = Profile.ResolveProfile(Map(
                "station", 1, "profiles", Map(
                    "default", Map(
                        "api", Map("pad", 5, "pod", Map("base", "http://pod")),
                        "sdk", Map("pad", "text", "pod", Vals(1))),
                    "live", Map("api", Map("pod", true), "sdk", Map("pod", null)))), "live");
            Eq(Descriptor.CanonicalSerialize(profile["api"]),
                "{\"pad\":{},\"pod\":{\"base\":\"http://pod\"}}", "the api report");
            Eq(Descriptor.CanonicalSerialize(profile["sdk"]),
                "{\"pad\":{\"active\":true,\"feature\":{}},"
                + "\"pod\":{\"active\":true,\"base\":\"http://pod\",\"feature\":{}}}",
                "the instances");
        });
    }
}

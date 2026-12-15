// The declarative front door (design 6), a port of the canonical
// typescript/src/Station.ts's. C# binds inverted (design 3.1), so a build
// hands the factory's constructor station-built options, as an app would.

using System;
using System.Collections.Generic;
using System.Globalization;

namespace Voxgig.Station
{
    public partial class Station
    {
        private readonly Dictionary<string, object> clients = new Dictionary<string, object>();

        // A create() registers under a fresh tag, and keeps the block, the
        // secret name and the features of the instance it was built from.
        private readonly Dictionary<string, string> aliasOf = new Dictionary<string, string>();

        private static readonly string[] Levels = { "feature", "api", "sdk" };

        /// <summary>Register an api's factory for the process (design 6.2); the
        /// same factory again is a no-op.</summary>
        public static FactoryEntry Provide(string api, Factory factory)
        {
            return FactoryTable.Provide(api, factory);
        }

        public static FactoryEntry FactoryFor(string api)
        {
            return FactoryTable.FactoryFor(api);
        }

        public static List<string> Provided()
        {
            return FactoryTable.Provided();
        }

        /// <summary>Test seam: empty the factory table.</summary>
        public static void ResetFactories()
        {
            FactoryTable.Reset();
        }

        /// <summary>The client of a declared instance, built once and cached.</summary>
        public object Sdk(string name)
        {
            lock (gate)
            {
                if (clients.TryGetValue(name, out object cached))
                {
                    return cached;
                }
                object client = Build(name, null, null);
                clients[name] = client;
                return client;
            }
        }

        /// <summary>A fresh, uncached client of a declared instance, under the
        /// lowest free tag of its api; `overrides` are per-call options.</summary>
        public object Create(string name, Dictionary<string, object> overrides = null)
        {
            lock (gate)
            {
                return Build(name, Autotag(name), overrides);
            }
        }

        // A declared ref reserves its tag whether or not it has been built.
        private string Autotag(string name)
        {
            string api = Profile.RefApi(name);
            Dictionary<string, object> declared = Declared();
            for (int n = 1; ; n++)
            {
                string ref_ = api + "$" + n.ToString(CultureInfo.InvariantCulture);
                if (!registry.ContainsKey(ref_) && !declared.ContainsKey(ref_))
                {
                    return ref_;
                }
            }
        }

        private object Build(string name, string tag, Dictionary<string, object> overrides)
        {
            if (closed)
            {
                throw new StationError("station_no_plugin", "station is closed");
            }

            Dictionary<string, object> declared = Declared();
            if (!(declared.GetValueOrDefault(name) is IDictionary<string, object>))
            {
                var names = new List<string>(declared.Keys);
                names.Sort(StringComparer.Ordinal);
                throw new StationError("station_no_instance",
                    "no declared instance \"" + name + "\"; declared: ["
                    + string.Join(", ", names) + "]");
            }
            Dictionary<string, object> block = Descriptor.AsMap(declared[name]);
            if (false.Equals(block.GetValueOrDefault("active")))
            {
                throw new StationError("station_instance_inactive",
                    "instance \"" + name + "\" is declared with `active: false`, which "
                    + "bars it from running while keeping it visible in instances()");
            }

            FactoryEntry entry = ResolveFactory(Profile.RefApi(name));
            var resolved = (Dictionary<string, object>)FeaturesOf(name)["merged"];

            // Per-call features join the merge last (design 3.3 step 9).
            // Options() places station's own entry, so no config can turn
            // off its reader, and a caller's per-call entry rides on it.
            var extra = new Dictionary<string, object>();
            object own = null;
            object perCall = Descriptor.GetProp(overrides, "feature");
            foreach (KeyValuePair<string, object> f in Feature.FeatureMap(perCall))
            {
                if ("station" == f.Key)
                {
                    own = f.Value;
                }
                else
                {
                    extra[f.Key] = f.Value;
                }
            }
            Dictionary<string, object> merged = Feature.MergeFeatures(new object[] { resolved, extra });

            // Every construction passes the checker, the call's own features
            // with the rest, so an unknown option fails here rather than
            // configuring nothing.
            List<Feature.Fault> faults = Feature.CheckFeatures(merged, entry.Descriptor);
            if (0 < faults.Count)
            {
                throw new StationError(faults[0].Code, Feature.FaultMessages(faults));
            }

            var kept = new List<Feature.Ordered>();
            foreach (Feature.Ordered o in OrderPinned(merged))
            {
                if ("station" != o.Name)
                {
                    kept.Add(o);
                }
            }
            List<object> feature = Feature.ComposeFeatures(kept);
            if (own is IDictionary<string, object> ownmap)
            {
                var fields = new Dictionary<string, object>(ownmap);
                fields["name"] = "station";
                feature.Add(fields);
            }

            Dictionary<string, object> opts = Profile.InstanceOptions(block, overrides);
            opts["feature"] = feature;

            string registerAs = name;
            if (null != tag && tag != name)
            {
                aliasOf[tag] = name;
                registerAs = tag;
            }

            return entry.Factory.Construct(Options(registerAs, opts));
        }

        private static FactoryEntry ResolveFactory(string api)
        {
            FactoryEntry entry = FactoryTable.FactoryFor(api);
            if (null != entry)
            {
                return entry;
            }
            throw new StationError("station_no_factory",
                "no factory for api \"" + api + "\"; call Station.Provide(\"" + api
                + "\", new Factory(config, construct)) with the generated package's "
                + "embedded config and constructor. `package` is not honoured in the C# "
                + "port: NuGet links a dependency at build time, and this port loads no "
                + "assembly by name at run time (§6.3)");
        }

        // `package` stays in the grammar, so one config serves a polyglot
        // fleet, and this port says once per api at open that it ignores it.
        private void WarnPackages()
        {
            var blocks = new Dictionary<string, object>(
                Descriptor.AsMap(profile.GetValueOrDefault("api")));
            foreach (KeyValuePair<string, object> block in Declared())
            {
                blocks[block.Key] = block.Value;
            }
            var refs = new List<string>(blocks.Keys);
            refs.Sort(StringComparer.Ordinal);
            var seen = new HashSet<string>();
            foreach (string ref_ in refs)
            {
                string api = Profile.RefApi(ref_);
                if (!(Descriptor.GetProp(blocks[ref_], "package") is string pkg)
                    || 0 == pkg.Length || !seen.Add(api))
                {
                    continue;
                }
                var ev = Event("station", api, null);
                ev["api"] = api;
                ev["meta"] = new Dictionary<string, object>
                {
                    ["warn"] = "`package` is not honoured in the C# port: NuGet links a "
                        + "dependency at build time, and this port loads no assembly by "
                        + "name at run time. api \"" + api + "\" must arrive by "
                        + "Station.Provide (§6.3); everything else in this config still "
                        + "applies",
                };
                Emit(ev);
            }
        }

        private Dictionary<string, object> Declared()
        {
            return Descriptor.AsMap(profile.GetValueOrDefault("sdk"));
        }

        /// <summary>The ref whose block configures an instance: the declared
        /// instance a Create() was built from, else the instance itself.</summary>
        public string DeclaredRef(string name)
        {
            lock (gate)
            {
                return aliasOf.TryGetValue(name, out string declared) ? declared : name;
            }
        }

        // Registration and the transport read one block, so the two cannot
        // disagree, and an auto-tagged instance reads its declared instance's.
        private Dictionary<string, object> BlockFor(string name)
        {
            return Profile.BlockOf(profile, DeclaredRef(name));
        }

        // --- features (design 8.7) ---

        /// <summary>One instance's features: `ordered` outermost first, `merged`
        /// across the levels, and `from`, the level that set each option.</summary>
        public Dictionary<string, object> FeaturesOf(string name)
        {
            string declared = DeclaredRef(name);
            string api = Profile.RefApi(declared);
            string pname = (string)profile["name"];
            object profiles = Descriptor.GetProp(raw, "profiles");
            object base_ = Descriptor.GetProp(profiles, "default");
            object overlay = "default" == pname ? null : Descriptor.GetProp(profiles, pname);

            var levels = new List<string>();
            foreach (string pfx in new[] { "default", pname })
            {
                foreach (string level in Levels)
                {
                    levels.Add(pfx + "." + level);
                }
            }
            List<object> sources = Feature.FeatureSources(base_, overlay, api, declared);

            var from = new Dictionary<string, object>();
            for (int at = 0; at < sources.Count; at++)
            {
                if (!(sources[at] is IDictionary<string, object> src))
                {
                    continue;
                }
                foreach (KeyValuePair<string, object> f in src)
                {
                    if (!(f.Value is IDictionary<string, object> entry))
                    {
                        continue;
                    }
                    Dictionary<string, object> into = FromOf(from, f.Key);
                    foreach (string key in entry.Keys)
                    {
                        into[key] = levels[at];
                    }
                }
            }

            Dictionary<string, object> merged = Feature.MergeFeatures(sources);

            // A block's budget is the SDK's ratelimit feature, configured by
            // station: an SDK without one fails as an unknown feature.
            object budget = Descriptor.GetProp(BlockFor(name).GetValueOrDefault("policy"), "budget");
            if (budget is IDictionary<string, object> limits)
            {
                var entry = merged.GetValueOrDefault("ratelimit") is IDictionary<string, object> prior
                    ? new Dictionary<string, object>(prior)
                    : new Dictionary<string, object>();
                entry["active"] = true;
                Dictionary<string, object> into = FromOf(from, "ratelimit");
                into["active"] = "policy.budget";
                if (null != Descriptor.GetProp(limits, "rps"))
                {
                    entry["rate"] = limits["rps"];
                    into["rate"] = "policy.budget";
                }
                if (null != Descriptor.GetProp(limits, "concurrency"))
                {
                    entry["burst"] = limits["concurrency"];
                    into["burst"] = "policy.budget";
                }
                merged = new Dictionary<string, object>(merged) { ["ratelimit"] = entry };
            }

            List<Feature.Ordered> ordered = OrderPinned(merged);

            var names = new List<object>();
            foreach (Feature.Ordered o in ordered)
            {
                names.Add(o.Name);
            }
            return new Dictionary<string, object>
            {
                ["ordered"] = names,
                ["merged"] = merged,
                ["from"] = from,
            };
        }

        // feature.station is reserved, so station is never in the merge,
        // but it joins the order so a constraint against it meets its pin.
        private static List<Feature.Ordered> OrderPinned(Dictionary<string, object> merged)
        {
            var withStation = new Dictionary<string, object>(merged)
            {
                ["station"] = new Dictionary<string, object> { ["active"] = true },
            };
            List<Feature.Ordered> ordered = Feature.ResolveOrder(withStation);
            Feature.CheckPin(ordered);
            return ordered;
        }

        private static Dictionary<string, object> FromOf(Dictionary<string, object> from, string fname)
        {
            if (!(from.GetValueOrDefault(fname) is Dictionary<string, object> into))
            {
                into = new Dictionary<string, object>();
                from[fname] = into;
            }
            return into;
        }

        /// <summary>The fleet feature view (design 8.7). A string filter matches a
        /// name or an api; a map takes `instance`, `api` and `feature`, which
        /// narrows the rows to where that feature is on.</summary>
        public List<object> Features(object filter = null)
        {
            bool loose = filter is string;
            object instance = loose ? filter : Descriptor.GetProp(filter, "instance");
            object api = loose ? filter : Descriptor.GetProp(filter, "api");

            var rows = new List<object>();
            foreach (Dictionary<string, object> row in Instances())
            {
                object name = row["name"];
                object rowapi = row["api"];
                if (null != instance && !Equals(name, instance) && !Equals(rowapi, instance))
                {
                    continue;
                }
                if (!loose && null != api && !Equals(rowapi, api))
                {
                    continue;
                }
                Dictionary<string, object> of = FeaturesOf((string)name);
                rows.Add(new Dictionary<string, object>
                {
                    ["instance"] = name,
                    ["api"] = rowapi,
                    ["ordered"] = of["ordered"],
                    ["merged"] = of["merged"],
                    ["from"] = of["from"],
                });
            }

            string want = loose ? null : Text(Descriptor.GetProp(filter, "feature"));
            if (null == want)
            {
                return rows;
            }
            var narrowed = new List<object>();
            foreach (Dictionary<string, object> row in rows)
            {
                var merged = (Dictionary<string, object>)row["merged"];
                if (null == merged.GetValueOrDefault(want))
                {
                    continue;
                }
                var ordered = new List<object>();
                foreach (object fname in (List<object>)row["ordered"])
                {
                    if (want.Equals(fname))
                    {
                        ordered.Add(fname);
                    }
                }
                narrowed.Add(new Dictionary<string, object>
                {
                    ["instance"] = row["instance"],
                    ["api"] = row["api"],
                    ["ordered"] = ordered,
                    ["merged"] = new Dictionary<string, object> { [want] = merged[want] },
                    ["from"] = new Dictionary<string, object>
                    {
                        [want] = ((Dictionary<string, object>)row["from"]).GetValueOrDefault(want)
                            ?? new Dictionary<string, object>(),
                    },
                });
            }
            return narrowed;
        }

        // --- the fleet (design 6.6) ---

        /// <summary>Every DECLARED instance, sorted by name, built or not, and
        /// inactive ones too; Plugins() lists live instances.</summary>
        public List<object> Instances()
        {
            lock (gate)
            {
                Dictionary<string, object> declared = Declared();
                var names = new List<string>(declared.Keys);
                names.Sort(StringComparer.Ordinal);
                var rows = new List<object>();
                foreach (string name in names)
                {
                    PluginEntry entry = registry.GetValueOrDefault(name);
                    rows.Add(new Dictionary<string, object>
                    {
                        ["name"] = name,
                        ["api"] = Profile.RefApi(name),
                        ["active"] = !false.Equals(Descriptor.GetProp(declared[name], "active")),
                        ["live"] = null != entry,
                        ["rung"] = null == entry ? "none" : entry.Rung,
                        ["block"] = declared[name],
                    });
                }
                return rows;
            }
        }

        /// <summary>Resolve and construct every active declared instance, turning
        /// the availability errors first use would raise into one report.</summary>
        public Dictionary<string, object> Check()
        {
            var ok = new List<object>();
            var failed = new List<object>();
            foreach (Dictionary<string, object> row in Instances())
            {
                if (!true.Equals(row["active"]))
                {
                    continue;
                }
                var name = (string)row["name"];
                try
                {
                    FactoryEntry entry = FactoryTable.FactoryFor((string)row["api"]);
                    if (null != entry)
                    {
                        List<Feature.Fault> faults = Feature.CheckFeatures(
                            (Dictionary<string, object>)FeaturesOf(name)["merged"], entry.Descriptor);
                        if (0 < faults.Count)
                        {
                            failed.Add(new Dictionary<string, object>
                            {
                                ["name"] = name,
                                ["code"] = faults[0].Code,
                                ["message"] = Feature.FaultMessages(faults),
                            });
                            continue;
                        }
                    }
                    Sdk(name);
                    ok.Add(name);
                }
                catch (Exception err)
                {
                    var fail = new Dictionary<string, object> { ["name"] = name };
                    if (err is StationError serr)
                    {
                        fail["code"] = serr.Code;
                    }
                    fail["message"] = err.Message;
                    failed.Add(fail);
                }
            }
            return new Dictionary<string, object> { ["ok"] = ok, ["failed"] = failed };
        }

        /// <summary>Resolve the secrets of the named instances, or of every active
        /// declared one, once per secret name. A name nobody declared or
        /// registered is a miss, never a lookup.</summary>
        public Dictionary<string, object> Warm(IList<string> names = null)
        {
            var wanted = new List<string>();
            if (null != names)
            {
                wanted.AddRange(names);
            }
            else
            {
                foreach (Dictionary<string, object> row in Instances())
                {
                    if (true.Equals(row["active"]))
                    {
                        wanted.Add((string)row["name"]);
                    }
                }
            }

            var warmed = new List<string>();
            var missed = new List<string>();
            var bysecret = new Dictionary<string, List<string>>();
            foreach (string name in wanted)
            {
                PluginEntry entry;
                bool declared;
                lock (gate)
                {
                    entry = registry.GetValueOrDefault(name);
                    declared = Declared().ContainsKey(name);
                }
                if (null == entry && !declared)
                {
                    missed.Add(name);
                    continue;
                }
                // R2 runs no chain here: warm means the proxy holds a grant for it.
                if ((null != entry && "R2" == entry.Rung)
                    || "proxy".Equals(BlockFor(name).GetValueOrDefault("resolve")))
                {
                    ProxySession session = null != link && null != entry
                        && link.Attached(Attach.AttachWait) ? link.Session(name, Attach.AttachWait) : null;
                    (null != session && null != session.Binding.Grant ? warmed : missed).Add(name);
                    continue;
                }
                // A hoisted credential answers for its own instance alone, so
                // it stays out of the lookup a secret name shares.
                if (broker.Hoisted(name))
                {
                    warmed.Add(name);
                    continue;
                }
                string secretname = entry?.Secretname
                    ?? FirstNonEmpty(Text(BlockFor(name).GetValueOrDefault("secret")))
                    ?? Descriptor.SecretnameDefault(DeclaredRef(name));
                if (!bysecret.TryGetValue(secretname, out List<string> group))
                {
                    group = new List<string>();
                    bysecret[secretname] = group;
                }
                group.Add(name);
            }

            foreach (KeyValuePair<string, List<string>> group in bysecret)
            {
                bool resolved = true;
                try
                {
                    broker.Value(group.Value[0], group.Key);
                }
                catch (Exception)
                {
                    resolved = false;
                }
                (resolved ? warmed : missed).AddRange(group.Value);
            }

            warmed.Sort(StringComparer.Ordinal);
            missed.Sort(StringComparer.Ordinal);
            return new Dictionary<string, object>
            {
                ["warmed"] = new List<object>(warmed),
                ["missed"] = new List<object>(missed),
            };
        }
    }
}

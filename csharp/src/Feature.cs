// SDK features in station.json (design 8), a port of the canonical
// typescript/src/feature.ts: the merge (8.3), activation and order (8.4),
// and the checker (8.5). The order is voxgig/plugin's resolveorder, carried
// here until this port takes plugin: of the features ready to place, the
// lower band goes first, then the one declared earlier.

using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Voxgig.Station
{
    public static class Feature
    {
        public static readonly IReadOnlyList<string> ReservedKeys = new[] { "active", "order" };

        public const double BandDefault = 0;
        public const double BandStation = 100;
        public const double BandTest = 200;

        public sealed class Ordered
        {
            public readonly string Name;
            public readonly double Band;
            public readonly object Entry;

            internal Ordered(string name, double band, object entry)
            {
                Name = name;
                Band = band;
                Entry = entry;
            }
        }

        public sealed class Fault
        {
            public readonly string Code;
            public readonly string Feature;
            public readonly string Key;
            public readonly string Message;

            internal Fault(string code, string feature, string key, string message)
            {
                Code = code;
                Feature = feature;
                Key = key;
                Message = message;
            }
        }

        // --- 8.3, the merge ---

        public static Dictionary<string, object> MergeFeatures(IEnumerable<object> sources)
        {
            var out_ = new Dictionary<string, object>();
            foreach (object src in sources)
            {
                if (!(src is IDictionary<string, object> map))
                {
                    continue;
                }
                foreach (KeyValuePair<string, object> e in map)
                {
                    if (!(e.Value is IDictionary<string, object> entry))
                    {
                        out_[e.Key] = e.Value;
                        continue;
                    }
                    var merged = out_.GetValueOrDefault(e.Key) is IDictionary<string, object> prior
                        ? new Dictionary<string, object>(prior)
                        : new Dictionary<string, object>();
                    foreach (KeyValuePair<string, object> kv in entry)
                    {
                        merged[kv.Key] = kv.Value;
                    }
                    out_[e.Key] = merged;
                }
            }
            return out_;
        }

        public static List<object> FeatureSources(object base_, object overlay, string api, string ref_)
        {
            return new List<object>
            {
                Get(base_, "feature"),
                Get(Get(Get(base_, "api"), api), "feature"),
                Get(Get(Get(base_, "sdk"), ref_), "feature"),
                Get(overlay, "feature"),
                Get(Get(Get(overlay, "api"), api), "feature"),
                Get(Get(Get(overlay, "sdk"), ref_), "feature"),
            };
        }

        // --- 8.4, activation and order ---

        public static double DefaultBand(string name)
        {
            if ("test" == name)
            {
                return BandTest;
            }
            if ("station" == name)
            {
                return BandStation;
            }
            return BandDefault;
        }

        /// <summary>
        /// The active features, outermost first. A constraint naming a
        /// feature that is not present holds vacuously; one that cannot be
        /// met is station_feature_order, naming the features in the cycle.
        /// </summary>
        public static List<Ordered> ResolveOrder(IDictionary<string, object> merged)
        {
            var names = new List<string>();
            foreach (KeyValuePair<string, object> e in merged)
            {
                if (Active(e.Value))
                {
                    names.Add(e.Key);
                }
            }
            int count = names.Count;
            var pos = new Dictionary<string, int>();
            for (int i = 0; i < count; i++)
            {
                pos[names[i]] = i;
            }
            var bands = new double[count];
            var edges = new List<int>[count];
            for (int i = 0; i < count; i++)
            {
                bands[i] = BandOf(names[i], merged[names[i]]);
                edges[i] = new List<int>();
            }
            for (int i = 0; i < count; i++)
            {
                object order = Get(merged[names[i]], "order");
                foreach (int t in Targets(Get(order, "after"), pos))
                {
                    edges[t].Add(i);
                }
                foreach (int t in Targets(Get(order, "before"), pos))
                {
                    edges[i].Add(t);
                }
            }

            var indeg = new int[count];
            foreach (List<int> from in edges)
            {
                foreach (int to in from)
                {
                    indeg[to] += 1;
                }
            }

            var placed = new List<int>();
            var ready = new List<int>();
            for (int i = 0; i < count; i++)
            {
                if (0 == indeg[i])
                {
                    ready.Add(i);
                }
            }
            while (0 < ready.Count)
            {
                ready.Sort((a, b) => bands[a] != bands[b] ? bands[a].CompareTo(bands[b]) : a - b);
                int next = ready[0];
                ready.RemoveAt(0);
                placed.Add(next);
                foreach (int to in edges[next])
                {
                    indeg[to] -= 1;
                    if (0 == indeg[to])
                    {
                        ready.Add(to);
                    }
                }
            }

            if (placed.Count != count)
            {
                var stuck = new List<string>();
                for (int i = 0; i < count; i++)
                {
                    if (!placed.Contains(i))
                    {
                        stuck.Add(names[i]);
                    }
                }
                stuck.Sort(StringComparer.Ordinal);
                throw new StationError("station_feature_order",
                    "feature ordering constraints form a cycle among [" + string.Join(", ", stuck) + "]");
            }

            var out_ = new List<Ordered>();
            foreach (int i in placed)
            {
                out_.Add(new Ordered(names[i], bands[i], merged[names[i]]));
            }
            return out_;
        }

        private static double BandOf(string name, object entry)
        {
            object band = Get(Get(entry, "order"), "band");
            return Descriptor.IsNumber(band)
                ? Convert.ToDouble(band, CultureInfo.InvariantCulture)
                : DefaultBand(name);
        }

        private static List<int> Targets(object refs, Dictionary<string, int> pos)
        {
            var hit = new List<int>();
            IEnumerable many = null == refs
                ? new object[0]
                : refs is IList list ? list : new[] { refs };
            foreach (object one in many)
            {
                if (pos.TryGetValue(TextOf(one), out int at) && !hit.Contains(at))
                {
                    hit.Add(at);
                }
            }
            return hit;
        }

        private static bool Active(object entry)
        {
            if (!(entry is IDictionary<string, object> map))
            {
                return !false.Equals(entry);
            }
            return !false.Equals(Descriptor.GetProp(map, "active"));
        }

        /// <summary>
        /// station is the innermost wrapper: last, or immediately outside the
        /// base-transport feature when one is active.
        /// </summary>
        public static void CheckPin(List<Ordered> ordered)
        {
            int at = ordered.FindIndex(o => "station" == o.Name);
            if (-1 == at)
            {
                return;
            }
            int base_ = ordered.FindIndex(o => "test" == o.Name);
            int want = -1 == base_ ? ordered.Count - 1 : base_ - 1;
            if (at != want)
            {
                throw new StationError("station_feature_order",
                    "an ordering would move `station` away from immediately outside the base "
                    + "transport; its position is pinned innermost and is not orderable (§8.4)");
            }
        }

        // --- 8.5, the checker, derived from the descriptor ---

        public static List<Fault> CheckFeatures(IDictionary<string, object> merged, object descriptor)
        {
            var faults = new List<Fault>();
            var byname = new Dictionary<string, object>();
            if (Get(descriptor, "features") is IList declared)
            {
                foreach (object f in declared)
                {
                    byname[TextOf(Get(f, "name"))] = f;
                }
            }

            foreach (string name in SortedKeys(merged))
            {
                if (!byname.TryGetValue(name, out object spec))
                {
                    faults.Add(new Fault("station_feature_unknown", name, null,
                        "the SDK has no feature \"" + name + "\"; it declares ["
                        + string.Join(", ", SortedKeys(byname)) + "]"));
                    continue;
                }

                if (!(merged[name] is IDictionary<string, object> entry))
                {
                    continue;
                }
                var defaults = Get(spec, "options") as IDictionary<string, object>
                    ?? new Dictionary<string, object>();
                var typed = Get(spec, "optspec") as IDictionary<string, object>
                    ?? new Dictionary<string, object>();

                foreach (string key in SortedKeys(entry))
                {
                    if (ContainsKey(ReservedKeys, key))
                    {
                        continue;
                    }

                    if (!defaults.ContainsKey(key) && !typed.ContainsKey(key))
                    {
                        // A feature the SDK does not close is $OPEN in its own
                        // option spec, so refusing the key would be stricter
                        // than the SDK.
                        if (!true.Equals(Get(spec, "strict")))
                        {
                            continue;
                        }
                        var known = new SortedSet<string>(defaults.Keys, StringComparer.Ordinal);
                        known.UnionWith(typed.Keys);
                        faults.Add(new Fault("station_feature_option", name, key,
                            "feature \"" + name + "\" declares no option \"" + key
                            + "\"; it declares [" + string.Join(", ", known) + "]"));
                        continue;
                    }

                    // sdkgen widens every declared option to admit null, and
                    // a null default constrains nothing.
                    object value = entry[key];
                    if (null == value)
                    {
                        continue;
                    }

                    // The type outranks the default, as in sdkgen's option spec.
                    List<string> want = typed.ContainsKey(key)
                        ? SpecKinds(typed[key])
                        : null == defaults[key] ? null : new List<string> { KindOf(defaults[key]) };
                    string got = KindOf(value);
                    if (null != want && !want.Contains(got))
                    {
                        faults.Add(new Fault("station_feature_option", name, key,
                            "feature \"" + name + "\" option \"" + key + "\" expects "
                            + string.Join(" or ", want) + ", but found " + got + ": "
                            + Stringify(value)));
                    }
                }
            }

            return faults;
        }

        public static string FaultMessages(List<Fault> faults)
        {
            var messages = new List<string>();
            foreach (Fault f in faults)
            {
                messages.Add(f.Message);
            }
            return string.Join("; ", messages);
        }

        private static readonly Dictionary<string, string> TokenKind = new Dictionary<string, string>
        {
            ["MAP"] = "map",
            ["LIST"] = "list",
            ["ARRAY"] = "list",
            ["STRING"] = "string",
            ["NUMBER"] = "number",
            ["INTEGER"] = "number",
            ["DECIMAL"] = "number",
            ["BOOLEAN"] = "boolean",
            ["FUNCTION"] = "function",
            ["NULL"] = "null",
            ["NIL"] = "null",
        };

        private static readonly Regex TokenRe =
            new Regex(@"^`\$([A-Z]+)`\z", RegexOptions.CultureInvariant);

        // The kinds an `optspec` type admits, or null when it admits any.
        private static List<string> SpecKinds(object spec)
        {
            if (spec is string text)
            {
                Match token = TokenRe.Match(text);
                if (!token.Success)
                {
                    return new List<string> { KindOf(text) };
                }
                return TokenKind.TryGetValue(token.Groups[1].Value, out string kind)
                    ? new List<string> { kind }
                    : null;
            }

            if (spec is IList list && 0 < list.Count && "`$NOF`".Equals(list[0]))
            {
                // A value has one kind, so the alternatives bound it only
                // when at least one of them has to admit it.
                if (LeastOf(1 < list.Count ? list[1] : null) < 1)
                {
                    return null;
                }
                var kinds = new List<string>();
                for (int i = 2; i < list.Count; i++)
                {
                    List<string> some = SpecKinds(list[i]);
                    if (null == some)
                    {
                        return null;
                    }
                    foreach (string k in some)
                    {
                        if (!kinds.Contains(k))
                        {
                            kinds.Add(k);
                        }
                    }
                }
                return kinds;
            }

            if (spec is IList exact && 0 < exact.Count && "`$EXACT`".Equals(exact[0]))
            {
                var kinds = new List<string>();
                for (int i = 1; i < exact.Count; i++)
                {
                    string k = KindOf(exact[i]);
                    if (!kinds.Contains(k))
                    {
                        kinds.Add(k);
                    }
                }
                return kinds;
            }

            return new List<string> { KindOf(spec) };
        }

        // The fewest alternatives a `$NOF` count requires to admit a value.
        private static double LeastOf(object count)
        {
            if (Descriptor.IsNumber(count))
            {
                return Convert.ToDouble(count, CultureInfo.InvariantCulture);
            }
            object min = Get(count, "min");
            return Descriptor.IsNumber(min) ? Convert.ToDouble(min, CultureInfo.InvariantCulture) : 0;
        }

        private static string KindOf(object v)
        {
            if (null == v)
            {
                return "null";
            }
            if (v is string)
            {
                return "string";
            }
            if (v is IList)
            {
                return "list";
            }
            if (Descriptor.IsNumber(v))
            {
                return "number";
            }
            if (v is IDictionary<string, object>)
            {
                return "map";
            }
            if (v is bool)
            {
                return "boolean";
            }
            if (v is Delegate)
            {
                return "function";
            }
            return "object";
        }

        // JSON.stringify's rendering: the map's own key order, unlike the
        // canonical serialization, which sorts.
        private static string Stringify(object v)
        {
            var out_ = new StringBuilder();
            Stringify(v, out_);
            return out_.ToString();
        }

        private static void Stringify(object v, StringBuilder out_)
        {
            if (v is IDictionary<string, object> map)
            {
                out_.Append('{');
                bool first = true;
                foreach (KeyValuePair<string, object> e in map)
                {
                    if (!first)
                    {
                        out_.Append(',');
                    }
                    first = false;
                    Descriptor.Quote(e.Key, out_);
                    out_.Append(':');
                    Stringify(e.Value, out_);
                }
                out_.Append('}');
                return;
            }
            if (v is IList list && !(v is string))
            {
                out_.Append('[');
                for (int i = 0; i < list.Count; i++)
                {
                    if (0 < i)
                    {
                        out_.Append(',');
                    }
                    Stringify(list[i], out_);
                }
                out_.Append(']');
                return;
            }
            out_.Append(Descriptor.CanonicalSerialize(v));
        }

        /// <summary>
        /// The resolved order as the ARRAY FORM the constructor takes. The
        /// resolver runs outermost first; the array is init order, innermost
        /// first, as each wrapper wraps what the earlier ones left.
        /// </summary>
        public static List<object> ComposeFeatures(List<Ordered> ordered)
        {
            var out_ = new List<object>();
            for (int i = ordered.Count - 1; 0 <= i; i--)
            {
                Ordered o = ordered[i];
                var entry = new Dictionary<string, object> { ["name"] = o.Name, ["active"] = true };
                if (o.Entry is IDictionary<string, object> map)
                {
                    foreach (KeyValuePair<string, object> kv in map)
                    {
                        if (!ContainsKey(ReservedKeys, kv.Key))
                        {
                            entry[kv.Key] = kv.Value;
                        }
                    }
                }
                out_.Add(entry);
            }
            return out_;
        }

        /// <summary>sdkgen's ordered list form of `options.feature`, or a map, as a map.</summary>
        public static Dictionary<string, object> FeatureMap(object feature)
        {
            if (!(feature is IList list) || feature is string)
            {
                return feature is IDictionary<string, object> map
                    ? new Dictionary<string, object>(map)
                    : new Dictionary<string, object>();
            }
            var out_ = new Dictionary<string, object>();
            foreach (object f in list)
            {
                if (f is IDictionary<string, object> fmap && Descriptor.GetProp(fmap, "name") is string name)
                {
                    var entry = new Dictionary<string, object>(fmap);
                    entry.Remove("name");
                    out_[name] = entry;
                }
            }
            return out_;
        }

        private static object Get(object m, string key)
        {
            return null == key ? null : Descriptor.GetProp(m, key);
        }

        private static string TextOf(object v)
        {
            return v is string text ? text : Descriptor.CanonicalSerialize(v);
        }

        private static bool ContainsKey(IReadOnlyList<string> keys, string key)
        {
            foreach (string k in keys)
            {
                if (k == key)
                {
                    return true;
                }
            }
            return false;
        }

        private static List<string> SortedKeys<T>(IDictionary<string, T> map)
        {
            var keys = new List<string>(map.Keys);
            keys.Sort(StringComparer.Ordinal);
            return keys;
        }
    }
}

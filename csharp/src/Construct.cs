// What station hands an SDK's constructor (station design 3.6, the
// `construct` corpus section). Nothing is written into an SDK's options
// after this.
//
// A port of typescript/src/construct.ts, which is canonical.

using System;
using System.Collections;
using System.Collections.Generic;

namespace Voxgig.Station
{
    public static class Construct
    {
        /// <summary>The names any sdkgen SDK has used for a credential option.</summary>
        public static readonly IReadOnlyList<string> CredentialOptionNames =
            new[] { "apikey", "token", "username", "password", "secret" };

        /// <summary>Where the transport wrap puts the placeholder the SDK did not (design 5.3).</summary>
        public sealed class Place
        {
            public readonly string In;
            public readonly string Name;
            public readonly string Prefix;

            public Place(string in_, string name, string prefix)
            {
                In = in_;
                Name = name;
                Prefix = prefix;
            }

            /// <summary>A place as the corpus spells it, or null for none.</summary>
            public static Place Of(object node)
            {
                if (!(node is IDictionary<string, object> map))
                {
                    return null;
                }
                return new Place(TextOf(map, "in"), TextOf(map, "name"), TextOf(map, "prefix"));
            }

            public Dictionary<string, object> ToMap()
            {
                return new Dictionary<string, object>
                {
                    ["in"] = In,
                    ["name"] = Name,
                    ["prefix"] = Prefix,
                };
            }
        }

        /// <summary>What construction makes of a caller's options.</summary>
        public sealed class Stripped
        {
            public readonly Dictionary<string, object> Options;
            public readonly Dictionary<string, object> Calleropts;
            // Every credential option taken out, whatever its value.
            public readonly Dictionary<string, object> Taken;

            internal Stripped(Dictionary<string, object> options,
                Dictionary<string, object> calleropts, Dictionary<string, object> taken)
            {
                Options = options;
                Calleropts = calleropts;
                Taken = taken;
            }
        }

        /// <summary>What became of the values construction took out.</summary>
        public sealed class Classified
        {
            public readonly SortedDictionary<string, string> Hoisted;
            public readonly List<string> Dropped;
            public readonly List<string> Kept;

            internal Classified(SortedDictionary<string, string> hoisted, List<string> dropped,
                List<string> kept)
            {
                Hoisted = hoisted;
                Dropped = dropped;
                Kept = kept;
            }
        }

        /// <summary>The options a descriptor's auth names for its credentials, in position order.</summary>
        public static List<string> CredentialOptions(IDictionary<string, object> auth)
        {
            var out_ = new List<string>();
            if (null == auth || !true.Equals(Descriptor.GetProp(auth, "active")))
            {
                return out_;
            }
            if (Descriptor.GetProp(auth, "credential") is IList list)
            {
                foreach (object one in list)
                {
                    out_.Add(Attach.StringText(Descriptor.GetProp(one, "option")));
                }
            }
            return out_;
        }

        /// <summary>Auth is switched off where the options' `auth` is null or not active.</summary>
        public static bool SwitchedOff(object opts)
        {
            if (!(opts is IDictionary<string, object> map))
            {
                return false;
            }
            object auth = map.TryGetValue("auth", out object found) ? found : null;
            return (map.ContainsKey("auth") && null == auth)
                || (auth is IDictionary<string, object> && false.Equals(Descriptor.GetProp(auth, "active")));
        }

        /// <summary>
        /// The credential options taken out of `opts`, the options without
        /// them, and, for a known API key or bearer token, the placeholder at
        /// each. `opts` is not changed.
        /// </summary>
        public static Stripped Strip(IDictionary<string, object> auth, bool known, object opts,
            string placeholder)
        {
            List<string> ids = CredentialOptions(auth);
            bool signs = null != auth && "hmac".Equals(Descriptor.GetProp(auth, "kind"));
            var names = new List<string>();
            if (known)
            {
                var all = new SortedSet<string>(CredentialOptionNames, StringComparer.Ordinal);
                all.UnionWith(ids);
                foreach (string name in all)
                {
                    if (!(signs && ids.Contains(name)))
                    {
                        names.Add(name);
                    }
                }
            }
            else
            {
                names.AddRange(CredentialOptionNames);
            }

            Dictionary<string, object> options = opts is IDictionary<string, object> given
                ? Descriptor.AsMap(given) : new Dictionary<string, object>();
            var taken = new Dictionary<string, object>();
            foreach (string name in names)
            {
                Out out_ = TakeOut(options, Keys(name));
                if (out_.Had)
                {
                    options = (Dictionary<string, object>)out_.Map;
                    taken[name] = out_.Value;
                }
            }

            Dictionary<string, object> calleropts = options;
            var drop = new List<string>(CredentialOptionNames) { "key" };
            if (known)
            {
                drop.AddRange(ids);
            }
            foreach (string name in drop)
            {
                calleropts = (Dictionary<string, object>)TakeOut(calleropts, Keys(name)).Map;
            }

            object kind = null == auth ? null : Descriptor.GetProp(auth, "kind");
            if (known && null != auth && true.Equals(Descriptor.GetProp(auth, "active"))
                && !SwitchedOff(opts) && ("apikey".Equals(kind) || "bearer".Equals(kind)))
            {
                foreach (string id in ids)
                {
                    options = PutIn(options, Keys(id), placeholder);
                }
            }

            return new Stripped(options, calleropts, taken);
        }

        public static string RungOf(IDictionary<string, object> auth, bool switched, object resolve)
        {
            if (null == auth || !true.Equals(Descriptor.GetProp(auth, "active"))
                || "hmac".Equals(Descriptor.GetProp(auth, "kind")) || switched)
            {
                return "none";
            }
            return "proxy".Equals(resolve) ? "R2" : "R1";
        }

        /// <summary>
        /// What became of the values construction took out, once the
        /// instance's auth is known, and which credential options the SDK
        /// still holds.
        /// </summary>
        public static Classified Classify(IDictionary<string, object> auth,
            IDictionary<string, object> taken, IDictionary<string, object> options,
            string placeholder, string rung)
        {
            List<string> ids = CredentialOptions(auth);
            var hoisted = new SortedDictionary<string, string>(StringComparer.Ordinal);
            var dropped = new List<string>();
            var names = null == taken ? new List<string>() : new List<string>(taken.Keys);
            names.Sort(StringComparer.Ordinal);
            foreach (string name in names)
            {
                if (!(taken[name] is string value) || 0 == value.Length || placeholder == value)
                {
                    continue;
                }
                if ("none" != rung && ids.Contains(name))
                {
                    hoisted[name] = value;
                }
                else
                {
                    dropped.Add(name);
                }
            }
            var kept = new SortedSet<string>(StringComparer.Ordinal);
            foreach (string id in ids)
            {
                if (OptionValue(options, id) is string value && 0 < value.Length && placeholder != value)
                {
                    kept.Add(id);
                }
            }
            return new Classified(hoisted, dropped, new List<string>(kept));
        }

        /// <summary>Where the transport wrap puts the placeholder the SDK did not, or null.</summary>
        public static Place PlaceOf(IDictionary<string, object> auth, IDictionary<string, object> opts,
            string rung)
        {
            if ("none" == rung || null == auth)
            {
                return null;
            }
            object given = Descriptor.GetProp(opts, "auth");
            object in_ = Descriptor.GetProp(auth, "in");
            string where = (null == in_ ? "header" : Attach.StringText(in_)).ToLowerInvariant();
            string at = "query" == where || "cookie" == where ? where : "header";
            string name = Descriptor.GetProp(given, "name") is string own && 0 < own.Length ? own
                : Descriptor.GetProp(auth, "name") is string declared && 0 < declared.Length ? declared
                : "Authorization";
            object prefix = Descriptor.GetProp(auth, "prefix");
            return new Place(at, "header" == at ? name.ToLowerInvariant() : name,
                Descriptor.GetProp(given, "prefix") is string ownPrefix ? ownPrefix
                    : null == prefix ? "" : Attach.StringText(prefix));
        }

        /// <summary>The whole construction step, as the corpus states it.</summary>
        public static Dictionary<string, object> Of(IDictionary<string, object> spec, string placeholder)
        {
            var auth = Descriptor.GetProp(spec, "auth") as IDictionary<string, object>;
            object opts = Descriptor.GetProp(spec, "opts");
            Stripped stripped = Strip(auth, true.Equals(Descriptor.GetProp(spec, "known")), opts,
                placeholder);
            string rung = RungOf(auth, SwitchedOff(opts), Descriptor.GetProp(spec, "resolve"));
            Classified classified = Classify(auth, stripped.Taken, stripped.Options, placeholder, rung);
            Place place = PlaceOf(auth, stripped.Options, rung);
            var hoisted = new Dictionary<string, object>();
            foreach (KeyValuePair<string, string> one in classified.Hoisted)
            {
                hoisted[one.Key] = one.Value;
            }
            return new Dictionary<string, object>
            {
                ["calleropts"] = stripped.Calleropts,
                ["dropped"] = new List<object>(classified.Dropped),
                ["hoisted"] = hoisted,
                ["kept"] = new List<object>(classified.Kept),
                ["options"] = stripped.Options,
                ["place"] = null == place ? (object)false : place.ToMap(),
                ["rung"] = rung,
            };
        }

        public static object OptionValue(IDictionary<string, object> options, string id)
        {
            object at = options;
            foreach (string key in Keys(id))
            {
                if (!(at is IDictionary<string, object> map) || !map.TryGetValue(key, out object next))
                {
                    return null;
                }
                at = next;
            }
            return at;
        }

        private sealed class Out
        {
            public readonly object Map;
            public readonly bool Had;
            public readonly object Value;

            public Out(object map, bool had, object value)
            {
                Map = map;
                Had = had;
                Value = value;
            }
        }

        // A copy of each map on the path; a map the removal empties goes too.
        private static Out TakeOut(object map, string[] keys)
        {
            string key = keys[0];
            if (!(map is IDictionary<string, object> node) || !node.ContainsKey(key))
            {
                return new Out(map, false, null);
            }
            if (1 == keys.Length)
            {
                var others = new Dictionary<string, object>(node);
                object value = others[key];
                others.Remove(key);
                return new Out(others, true, value);
            }
            Out inner = TakeOut(node[key], keys[1..]);
            if (!inner.Had)
            {
                return new Out(map, false, null);
            }
            var out_ = new Dictionary<string, object>(node);
            if (inner.Map is IDictionary<string, object> emptied && 0 == emptied.Count)
            {
                out_.Remove(key);
            }
            else
            {
                out_[key] = inner.Map;
            }
            return new Out(out_, true, inner.Value);
        }

        private static Dictionary<string, object> PutIn(object map, string[] keys, object value)
        {
            var base_ = map as IDictionary<string, object>;
            var out_ = null == base_
                ? new Dictionary<string, object>() : new Dictionary<string, object>(base_);
            string key = keys[0];
            out_[key] = 1 == keys.Length ? value
                : PutIn(Descriptor.GetProp(base_, key), keys[1..], value);
            return out_;
        }

        private static string[] Keys(string id)
        {
            return id.Split('.');
        }

        private static string TextOf(IDictionary<string, object> map, string key)
        {
            return map.TryGetValue(key, out object val) && null != val ? Attach.StringText(val) : null;
        }
    }
}

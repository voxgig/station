// The descriptor normalizer and canonical serializer (station design 4):
// a generated SDK's embedded config, normalized into descriptor v1 - a
// VIEW over the config, never a second model - plus the one canonical
// byte serialization every port must agree on.
//
// A port of typescript/src/descriptor.ts, which is canonical.

using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

using Voxgig.Sekreto;

namespace Voxgig.Station
{
    public static class Descriptor
    {
        private static readonly Regex NonToken = new Regex("[^A-Z0-9]+", RegexOptions.Compiled);
        private static readonly Regex EdgeUnderscores = new Regex("^_+|_+$", RegexOptions.Compiled);

        /// <summary>A normalized descriptor plus any legacy warnings.</summary>
        public sealed class Normalized
        {
            public readonly Dictionary<string, object> Descriptor;
            public readonly List<string> Warnings;

            internal Normalized(Dictionary<string, object> descriptor, List<string> warnings)
            {
                Descriptor = descriptor;
                Warnings = warnings;
            }
        }

        /// <summary>
        /// The ONLY way to build an env-var token in station, mirroring
        /// sdkgen's packageMeta envToken exactly: 'gnarly-pets' ->
        /// 'GNARLY_PETS'. The `secretname` corpus section pins the round-trip
        /// against sekreto's EnvKey() and sdkgen's envName() - the one place
        /// three grammars meet.
        /// </summary>
        public static string EnvToken(object name)
        {
            string text = null == name ? "" : Convert.ToString(name, CultureInfo.InvariantCulture);
            return EdgeUnderscores.Replace(
                NonToken.Replace((text ?? "").ToUpperInvariant(), "_"), "");
        }

        /// <summary>
        /// The default sekreto name for a plugin (design 5.1): EnvToken(slug)
        /// lowercased, plus '.apikey'. sekreto's EnvKey() then yields exactly
        /// the env var the SDK's README documents: gnarly_pets.apikey ->
        /// GNARLY_PETS_APIKEY. A second credential, Basic's password, takes
        /// '.secret'.
        /// </summary>
        public static string SecretnameDefault(string slug, int index = 0)
        {
            return EnvToken(slug).ToLowerInvariant() + (1 == index ? ".secret" : ".apikey");
        }

        /// <summary>A block's `secret` names credentials by position; a string is a list of one.</summary>
        public static string WrittenSecret(object secret, int index)
        {
            object name = 0 == index ? secret : null;
            if (secret is IList names)
            {
                name = index < names.Count ? names[index] : null;
            }
            return name is string text && 0 < text.Length ? text : null;
        }

        public static readonly IReadOnlyList<string> SecretOrdinals = new[] { "first", "second" };

        /// <summary>
        /// A profile's `secret` and the station feature's option are checked
        /// alike: one name, or a list of at most two, each a name sekreto accepts.
        /// </summary>
        public static void CheckSecret(object secret, string where)
        {
            if (!(secret is IList names))
            {
                if (!Names.ValidName(secret))
                {
                    throw new StationError("station_secret_name",
                        where + "secret name rejected by sekreto: " + Attach.JsonText(secret));
                }
                return;
            }
            if (SecretOrdinals.Count < names.Count)
            {
                throw new StationError("station_config_invalid",
                    where + "secret lists " + names.Count.ToString(CultureInfo.InvariantCulture)
                    + " secret names, but an instance has at most two credentials (§5.1)");
            }
            for (int i = 0; i < names.Count; i++)
            {
                if (!Names.ValidName(names[i]))
                {
                    throw new StationError("station_secret_name",
                        where + SecretOrdinals[i] + " secret name rejected by sekreto: "
                        + Attach.JsonText(names[i]));
                }
            }
        }

        /// <summary>
        /// The station feature's own `secret` option: unset when null or '',
        /// its default, and otherwise checked, since the SDK passes any value
        /// through.
        /// </summary>
        public static object SecretOption(string ref_, object option)
        {
            if (null == option || "".Equals(option))
            {
                return null;
            }
            CheckSecret(option, "instance \"" + ref_ + "\" feature \"station\" option \"secret\": ");
            return option;
        }

        /// <summary>The option replaces the block's whole wherever it is set.</summary>
        public static string SecretnameOf(string ref_, int index, object secret, object option = null)
        {
            return WrittenSecret(SecretOption(ref_, option) ?? secret, index)
                ?? SecretnameDefault(ref_, index);
        }

        // Best-effort slug from a camel name, for SDKs whose embedded config
        // predates main.slug (design 4 legacy sentinels). The hyphen caveat is
        // real: 'VoxgigSolardemo' -> 'voxgigsolardemo', NOT 'voxgig-solardemo'
        // - callers surface a warning event when this path is taken.
        internal static string LegacySlug(string name)
        {
            return (null == name ? "" : name).ToLowerInvariant();
        }

        /// <summary>
        /// Normalize a generated SDK's embedded config into descriptor v1
        /// (design 4). The config is the one every SDK carries (Config.main /
        /// .feature / .options / .entity); the descriptor is a VIEW over it.
        /// Returns the descriptor plus any legacy warnings.
        /// </summary>
        public static Normalized NormalizeDescriptor(object config, object activeFeatures)
        {
            var warnings = new List<string>();
            Dictionary<string, object> main = AsMap(GetProp(config, "main"));
            Dictionary<string, object> options = AsMap(GetProp(config, "options"));

            string name = TextOr(main.GetValueOrDefault("name"), "");
            string slug = TextOr(main.GetValueOrDefault("slug"), "");
            if (0 == slug.Length)
            {
                slug = LegacySlug(name);
                warnings.Add("descriptor: legacy config has no main.slug; derived \"" + slug
                    + "\" from the camel name - hyphens in the original name are lost");
            }

            string version = null == main.GetValueOrDefault("version")
                ? "0.0.0" : Convert.ToString(main["version"], CultureInfo.InvariantCulture);
            string target = null == main.GetValueOrDefault("target")
                ? "unknown" : Convert.ToString(main["target"], CultureInfo.InvariantCulture);

            var server = new List<object>();
            object variable = GetProp(options.GetValueOrDefault("server"), "variable");
            Dictionary<string, object> svr = AsMap(variable is IDictionary<string, object>
                ? variable : options.GetValueOrDefault("server"));
            foreach (string key in SortedKeys(svr))
            {
                server.Add(new Dictionary<string, object>
                {
                    ["name"] = key,
                    ["value"] = Convert.ToString(svr[key], CultureInfo.InvariantCulture),
                });
            }

            Dictionary<string, object> auth = AuthOf(config, slug);

            var entities = new Dictionary<string, object>();
            Dictionary<string, object> entdefs = AsMap(GetProp(config, "entity"));
            foreach (string ename in SortedKeys(entdefs))
            {
                Dictionary<string, object> e = AsMap(entdefs[ename]);

                var fields = new Dictionary<string, object>();
                if (e.GetValueOrDefault("fields") is IList<object> fdefs)
                {
                    foreach (object f in fdefs)
                    {
                        object fname = GetProp(f, "name");
                        if (null != f && null != fname)
                        {
                            var field = new Dictionary<string, object>
                            {
                                ["kind"] = TextOr(GetProp(f, "kind"), null) ?? KindOf(GetProp(f, "type")),
                            };
                            if (GetProp(f, "req") is true)
                            {
                                field["req"] = true;
                            }
                            fields[Convert.ToString(fname, CultureInfo.InvariantCulture)] = field;
                        }
                    }
                }

                var ops = new Dictionary<string, object>();
                Dictionary<string, object> opdefs = AsMap(e.GetValueOrDefault("op"));
                foreach (string opname in SortedKeys(opdefs))
                {
                    Dictionary<string, object> op = AsMap(opdefs[opname]);
                    var points = new List<object>();
                    if (op.GetValueOrDefault("points") is IList<object> pdefs)
                    {
                        foreach (object p in pdefs)
                        {
                            if (null == p)
                            {
                                continue;
                            }
                            var point = new Dictionary<string, object>
                            {
                                ["method"] = TextOr(GetProp(p, "method"), ""),
                            };
                            object path = GetProp(p, "orig");
                            if (null == path)
                            {
                                path = GetProp(p, "path");
                            }
                            point["path"] = null == path
                                ? "" : Convert.ToString(path, CultureInfo.InvariantCulture);

                            var pparams = new List<object>();
                            if (GetProp(p, "parts") is IList<object> parts)
                            {
                                foreach (object part in parts)
                                {
                                    string param = ParamOf(part);
                                    if (null != param)
                                    {
                                        pparams.Add(param);
                                    }
                                }
                            }
                            point["params"] = pparams;

                            object select = GetProp(p, "select");
                            if (null != select)
                            {
                                point["select"] = select;
                            }
                            points.Add(point);
                        }
                    }
                    ops[opname] = new Dictionary<string, object> { ["points"] = points };
                }

                entities[ename] = new Dictionary<string, object>
                {
                    ["fields"] = fields,
                    ["ops"] = ops,
                };
            }

            var features = new List<object>();
            Dictionary<string, object> featdefs = AsMap(GetProp(config, "feature"));
            Dictionary<string, object> factive = AsMap(activeFeatures);
            // 7.4: each row carries the feature's declared schema and its
            // transport role.
            foreach (string fname in SortedKeys(featdefs))
            {
                Dictionary<string, object> fdef = AsMap(featdefs[fname]);
                var row = new Dictionary<string, object>
                {
                    ["name"] = fname,
                    ["active"] = true.Equals(GetProp(factive.GetValueOrDefault(fname), "active")),
                };
                if (fdef.GetValueOrDefault("options") is IDictionary<string, object> fopts)
                {
                    row["options"] = fopts;
                }
                if (fdef.GetValueOrDefault("optspec") is IDictionary<string, object> optspec)
                {
                    row["optspec"] = optspec;
                }
                if (fdef.GetValueOrDefault("strict") is bool strict)
                {
                    row["strict"] = strict;
                }
                string transport = Convert.ToString(
                    fdef.GetValueOrDefault("transport"), CultureInfo.InvariantCulture);
                if (!string.IsNullOrEmpty(transport))
                {
                    row["transport"] = transport;
                }
                features.Add(row);
            }

            var descriptor = new Dictionary<string, object>
            {
                ["station"] = 1,
                ["name"] = name,
                ["slug"] = slug,
                ["envtoken"] = EnvToken(slug),
                ["version"] = version,
                ["target"] = target,
                ["base"] = TextOr(options.GetValueOrDefault("base"), ""),
                ["server"] = server,
                ["auth"] = auth,
                ["entities"] = entities,
                ["features"] = features,
            };

            return new Normalized(descriptor, warnings);
        }

        // sdkgen writes `auth.name` and `auth.in` only where they differ from
        // a header named Authorization, and its newer configs `in` on the
        // scheme alone.
        internal static Dictionary<string, object> AuthOf(object config, string slug)
        {
            object opts = GetProp(GetProp(config, "options"), "auth");
            bool active = opts is IDictionary<string, object>
                && !false.Equals(GetProp(opts, "active"));
            var auth = new Dictionary<string, object>
            {
                ["active"] = active,
                ["prefix"] = opts is IDictionary<string, object> ? OrEmpty(GetProp(opts, "prefix")) : "",
                ["secretname"] = SecretnameDefault(slug),
                ["credential"] = new List<object>(),
            };
            if (!active)
            {
                return auth;
            }

            Dictionary<string, object> primary = PrimaryScheme(config);
            string name = TextOr(GetProp(opts, "name"), null);
            if (null != name)
            {
                auth["name"] = name;
            }
            object where = null != TextOr(GetProp(opts, "in"), null)
                ? GetProp(opts, "in") : GetProp(GetProp(primary, "auth"), "in");
            if (null != TextOr(where, null))
            {
                auth["in"] = where;
            }

            string kind = CredentialKind(GetProp(primary, "kind"), opts, where);
            auth["kind"] = kind;

            var options = new List<string>();
            if (GetProp(config, "needs") is IList needs && 0 < needs.Count)
            {
                for (int i = 0; i < Math.Min(2, needs.Count); i++)
                {
                    options.Add(Attach.HeaderText(needs[i]));
                }
            }
            else
            {
                options.Add("apikey");
                if ("basic" == kind)
                {
                    options.Add("secret");
                }
            }
            var credential = new List<object>();
            for (int i = 0; i < options.Count; i++)
            {
                credential.Add(new Dictionary<string, object>
                {
                    ["option"] = options[i],
                    ["secretname"] = SecretnameDefault(slug, i),
                });
            }
            auth["credential"] = credential;
            return auth;
        }

        // The scheme whose `needs` are the config's, else the first.
        internal static Dictionary<string, object> PrimaryScheme(object config)
        {
            if (!(GetProp(config, "schemes") is IList schemes))
            {
                return null;
            }
            object needs = GetProp(config, "needs");
            string wanted = null == needs ? null : CanonicalSerialize(needs);
            Dictionary<string, object> first = null;
            foreach (object scheme in schemes)
            {
                if (!(scheme is IDictionary<string, object> map))
                {
                    continue;
                }
                first ??= AsMap(map);
                object own = GetProp(map, "needs");
                if (own is IList && CanonicalSerialize(own) == wanted)
                {
                    return AsMap(map);
                }
            }
            return first;
        }

        private static readonly string[] Kinds = { "apikey", "bearer", "basic", "hmac" };

        internal static string CredentialKind(object declared, object opts, object where)
        {
            if (declared is string text && Array.IndexOf(Kinds, text) >= 0)
            {
                return text;
            }
            if (true.Equals(GetProp(opts, "basic")))
            {
                return "basic";
            }
            if ("bearer" == OrEmpty(GetProp(opts, "prefix")).ToLowerInvariant()
                && (null == where || "header".Equals(where)))
            {
                return "bearer";
            }
            return "apikey";
        }

        // String(value || '').
        internal static string OrEmpty(object value)
        {
            if (null == value || false.Equals(value) || "".Equals(value))
            {
                return "";
            }
            if (IsNumber(value))
            {
                double number = Convert.ToDouble(value, CultureInfo.InvariantCulture);
                if (0 == number || double.IsNaN(number))
                {
                    return "";
                }
            }
            return Attach.HeaderText(value);
        }

        /// <summary>
        /// Canonical serialization (design 4): UTF-8, object keys sorted
        /// bytewise, no insignificant whitespace, minimal JSON escaping. The
        /// proxy dedupes registrations by a hash of this, so every language
        /// must produce identical bytes - the `canonical-serialize` corpus
        /// section carries the adversarial cases.
        /// </summary>
        public static string CanonicalSerialize(object value)
        {
            var out_ = new StringBuilder();
            Serialize(value, out_);
            return out_.ToString();
        }

        private static void Serialize(object value, StringBuilder out_)
        {
            if (null == value)
            {
                out_.Append("null");
                return;
            }
            if (value is bool flag)
            {
                out_.Append(flag ? "true" : "false");
                return;
            }
            if (value is string text)
            {
                Attach.Quote(text, out_);
                return;
            }
            if (IsNumber(value))
            {
                // Through a double, as the canonical holds every number.
                double num = Convert.ToDouble(value, CultureInfo.InvariantCulture);
                out_.Append(double.IsNaN(num) || double.IsInfinity(num) ? "null" : Attach.NumberText(num));
                return;
            }
            if (value is IDictionary<string, object> map)
            {
                // Bytewise sort: compare UTF-8 byte sequences, not UTF-16
                // code units.
                var keys = map.Keys.OrderBy(key => key, Comparer<string>.Create(CompareUtf8));
                out_.Append('{');
                bool first = true;
                foreach (string key in keys)
                {
                    if (!first)
                    {
                        out_.Append(',');
                    }
                    first = false;
                    Attach.Quote(key, out_);
                    out_.Append(':');
                    Serialize(map[key], out_);
                }
                out_.Append('}');
                return;
            }
            if (value is IList<object> list)
            {
                out_.Append('[');
                for (int index = 0; index < list.Count; index++)
                {
                    if (0 < index)
                    {
                        out_.Append(',');
                    }
                    Serialize(list[index], out_);
                }
                out_.Append(']');
                return;
            }
            out_.Append("null");
        }

        internal static bool IsNumber(object value)
        {
            return value is int || value is long || value is double
                || value is float || value is short || value is byte
                || value is decimal || value is uint || value is ulong
                || value is ushort || value is sbyte;
        }

        internal static int CompareUtf8(string a, string b)
        {
            // C# bytes are unsigned, so a UTF-8 lead byte (0x80+) already
            // sorts AFTER ASCII without any masking.
            byte[] ab = Encoding.UTF8.GetBytes(a);
            byte[] bb = Encoding.UTF8.GetBytes(b);
            int n = Math.Min(ab.Length, bb.Length);
            for (int index = 0; index < n; index++)
            {
                int c = ab[index].CompareTo(bb[index]);
                if (0 != c)
                {
                    return c;
                }
            }
            return ab.Length.CompareTo(bb.Length);
        }

        // A path parameter is written `:name`, or `{name}` as sdkgen writes it.
        internal static string ParamOf(object part)
        {
            if (!(part is string text))
            {
                return null;
            }
            if (text.StartsWith(":", StringComparison.Ordinal))
            {
                return text.Substring(1);
            }
            if (text.StartsWith("{", StringComparison.Ordinal) && text.EndsWith("}", StringComparison.Ordinal))
            {
                return text.Substring(1, text.Length - 2);
            }
            return null;
        }

        // A type is a backticked struct sentinel, or a `$ONE` list of them.
        internal static string KindOf(object type)
        {
            if (type is string text)
            {
                return text.StartsWith("`$", StringComparison.Ordinal) && text.EndsWith("`", StringComparison.Ordinal)
                    ? text.Substring(2, text.Length - 3) : text;
            }
            if (type is IList<object> list && 2 == list.Count && "`$ONE`".Equals(list[0])
                && list[1] is IList<object> members)
            {
                var kinds = new List<string>();
                foreach (object member in members)
                {
                    kinds.Add(KindOf(member));
                }
                return string.Join("|", kinds);
            }
            return "";
        }

        // --- small shared helpers (map-shaped data, sekreto style) ---

        public static Dictionary<string, object> AsMap(object val)
        {
            if (val is Dictionary<string, object> map)
            {
                return map;
            }
            if (val is IDictionary<string, object> imap)
            {
                return new Dictionary<string, object>(imap);
            }
            return new Dictionary<string, object>();
        }

        public static object GetProp(object val, string key)
        {
            if (val is IDictionary<string, object> map)
            {
                return map.TryGetValue(key, out object found) ? found : null;
            }
            return null;
        }

        internal static string TextOr(object val, string alt)
        {
            if (val is string text && 0 != text.Length)
            {
                return text;
            }
            return alt;
        }

        private static List<string> SortedKeys(Dictionary<string, object> map)
        {
            var keys = new List<string>(map.Keys);
            keys.Sort(StringComparer.Ordinal);
            return keys;
        }
    }
}

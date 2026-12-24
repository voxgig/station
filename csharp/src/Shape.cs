// station.json's shape (design 4.3), a port of typescript/src/shape.ts:
// defaults by NormalizeConfig, then ValidateConfig at open, reporting every
// fault in the file at once. struct's validate checks the shape, and a scan
// what a shape cannot say, credential values above all (design 5.2).

using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using Voxgig.Sekreto;
using Voxgig.Struct;

namespace Voxgig.Station
{
    public static class Shape
    {
        // An embedded byte copy of spec/config-shape.json, written by
        // `make sync-shape`. Each validate gets a clone of it.
        private static readonly object ConfigShape = LoadShape();

        private static readonly string[] CredentialKeys =
        {
            "apikey", "auth", "authorization", "token",
            "secret", "password", "credential", "bearer",
        };

        private static readonly string[] CredentialSuffix =
        {
            "_KEY", "_TOKEN", "_SECRET", "_PASSWORD",
        };

        private static readonly string[] BudgetKeys = { "concurrency", "rps" };

        private const int RunBound = 24;

        private static readonly Regex UnbrokenRun =
            new Regex("[A-Za-z0-9]{" + RunBound + ",}", RegexOptions.CultureInvariant);

        private static readonly Regex NonAlnum =
            new Regex("[^a-z0-9]+", RegexOptions.CultureInvariant);

        private static readonly Regex Authority =
            new Regex("^[a-zA-Z][a-zA-Z0-9+.-]*://([^/?#]*)", RegexOptions.CultureInvariant);

        private static object LoadShape()
        {
            using (Stream stream = typeof(Shape).Assembly.GetManifestResourceStream("config-shape.json"))
            using (var reader = new StreamReader(stream, new UTF8Encoding(false, true)))
            {
                return Json.Parse(reader.ReadToEnd());
            }
        }

        /// <summary>
        /// The config with its defaults applied, as a copy: the profile
        /// containers, each block's `active` and `feature`, and `active` on
        /// every map-valued feature entry.
        /// </summary>
        public static object NormalizeConfig(object raw)
        {
            if (!(raw is IDictionary<string, object> rawmap))
            {
                return raw;
            }
            var out_ = new Dictionary<string, object>(rawmap);
            if (!out_.ContainsKey("station"))
            {
                out_["station"] = 1L;
            }
            if (!out_.ContainsKey("profiles"))
            {
                out_["profiles"] = new Dictionary<string, object>();
            }
            if (!(out_["profiles"] is IDictionary<string, object> rawProfiles))
            {
                return out_;
            }

            var profiles = new Dictionary<string, object>();
            foreach (KeyValuePair<string, object> p in rawProfiles)
            {
                if (!(p.Value is IDictionary<string, object> praw))
                {
                    profiles[p.Key] = p.Value;
                    continue;
                }
                var prof = new Dictionary<string, object>(praw);

                if (!prof.ContainsKey("secrets"))
                {
                    prof["secrets"] = new Dictionary<string, object> { ["providers"] = EnvProviders() };
                }
                foreach (string key in new[] { "api", "sdk", "feature" })
                {
                    if (!prof.ContainsKey(key))
                    {
                        prof[key] = new Dictionary<string, object>();
                    }
                }
                if (prof["secrets"] is IDictionary<string, object> secrets
                    && !secrets.ContainsKey("providers"))
                {
                    prof["secrets"] = new Dictionary<string, object>(secrets)
                    {
                        ["providers"] = EnvProviders(),
                    };
                }
                prof["feature"] = NormFeatures(prof["feature"]);

                foreach (string bkey in new[] { "api", "sdk" })
                {
                    if (!(prof[bkey] is IDictionary<string, object> rawBlocks))
                    {
                        continue;
                    }
                    var blocks = new Dictionary<string, object>();
                    foreach (KeyValuePair<string, object> b in rawBlocks)
                    {
                        if (!(b.Value is IDictionary<string, object> braw))
                        {
                            blocks[b.Key] = b.Value;
                            continue;
                        }
                        var block = new Dictionary<string, object>(braw);
                        if (!block.ContainsKey("active"))
                        {
                            block["active"] = true;
                        }
                        if (!block.ContainsKey("feature"))
                        {
                            block["feature"] = new Dictionary<string, object>();
                        }
                        block["feature"] = NormFeatures(block["feature"]);
                        blocks[b.Key] = block;
                    }
                    prof[bkey] = blocks;
                }

                profiles[p.Key] = prof;
            }
            out_["profiles"] = profiles;
            return out_;
        }

        private static List<object> EnvProviders()
        {
            return new List<object> { new Dictionary<string, object> { ["kind"] = "env" } };
        }

        private static object NormFeatures(object f)
        {
            if (!(f is IDictionary<string, object> fmap))
            {
                return f;
            }
            var out_ = new Dictionary<string, object>();
            foreach (KeyValuePair<string, object> e in fmap)
            {
                if (e.Value is IDictionary<string, object> entry && !entry.ContainsKey("active"))
                {
                    out_[e.Key] = new Dictionary<string, object>(entry) { ["active"] = true };
                }
                else
                {
                    out_[e.Key] = e.Value;
                }
            }
            return out_;
        }

        /// <summary>Every fault in the file at once, in the canonical's order: the
        /// shape and the budget keys, then the keys an instance cannot be reached
        /// by, then reserved keys, then values where a secret name belongs.</summary>
        public static object ValidateConfig(object normalized)
        {
            var errs = new List<object>();
            StructUtils.Validate(normalized, StructUtils.Clone(ConfigShape),
                new InjectState { Errs = errs });

            Found found = ScanConfig(normalized);

            if (0 < errs.Count || 0 < found.Invalid.Count)
            {
                var all = new List<string>();
                foreach (object e in errs)
                {
                    all.Add(Convert.ToString(e, CultureInfo.InvariantCulture));
                }
                all.AddRange(found.Invalid);
                throw new StationError("station_config_invalid",
                    string.Join("; ", all) + RenameHint(normalized));
            }
            Profile.CheckKeys(normalized);
            if (0 < found.Reserved.Count)
            {
                throw new StationError("station_feature_reserved", string.Join("; ", found.Reserved));
            }
            if (0 < found.Secrets.Count)
            {
                throw new StationError("station_config_secret", string.Join("; ", found.Secrets));
            }
            return normalized;
        }

        private static IDictionary<string, object> ProfilesOf(object cfg)
        {
            return Descriptor.GetProp(cfg, "profiles") as IDictionary<string, object>
                ?? new Dictionary<string, object>();
        }

        private static string RenameHint(object cfg)
        {
            var hit = new List<string>();
            foreach (KeyValuePair<string, object> p in ProfilesOf(cfg))
            {
                if (p.Value is IDictionary<string, object> prof && prof.ContainsKey("plugin"))
                {
                    hit.Add("profiles." + p.Key);
                }
            }
            if (0 == hit.Count)
            {
                return "";
            }
            return "; rename `plugin` to `sdk` in " + string.Join(", ", hit)
                + " - the keys are unchanged, an untagged ref IS an api slug (§3.4)";
        }

        private sealed class Found
        {
            public readonly List<string> Secrets = new List<string>();
            public readonly List<string> Reserved = new List<string>();
            public readonly List<string> Invalid = new List<string>();
        }

        // In the file's own order, as the canonical walks it.
        private static Found ScanConfig(object cfg)
        {
            var found = new Found();
            foreach (KeyValuePair<string, object> p in ProfilesOf(cfg))
            {
                if (!(p.Value is IDictionary<string, object> prof))
                {
                    continue;
                }
                string ppath = "profiles." + p.Key;

                CheckFeatures(Descriptor.GetProp(prof, "feature"), ppath + ".feature", found);

                foreach (string bkey in new[] { "api", "sdk" })
                {
                    if (!(Descriptor.GetProp(prof, bkey) is IDictionary<string, object> blocks))
                    {
                        continue;
                    }
                    foreach (KeyValuePair<string, object> b in blocks)
                    {
                        if (!(b.Value is IDictionary<string, object> block))
                        {
                            continue;
                        }
                        string bpath = ppath + "." + bkey + "." + b.Key;

                        if (block.ContainsKey("secret"))
                        {
                            SecretNames(block["secret"], bpath + ".secret", found);
                        }
                        if (Descriptor.GetProp(block, "base") is string base_)
                        {
                            Userinfo(base_, bpath + ".base", found.Secrets);
                        }
                        Scan(Descriptor.GetProp(block, "options"), bpath + ".options", found);
                        CheckFeatures(Descriptor.GetProp(block, "feature"), bpath + ".feature", found);
                        CheckPolicy(Descriptor.GetProp(block, "policy"), bpath + ".policy", found.Invalid);
                    }
                }
            }
            return found;
        }

        // `station` is reserved: station composes its own wrap, and a config
        // that reconfigures it asks for a state the ordering rules cannot express.
        private static void CheckFeatures(object f, string path, Found found)
        {
            if (!(f is IDictionary<string, object> fmap))
            {
                return;
            }
            foreach (KeyValuePair<string, object> e in fmap)
            {
                if ("station" == e.Key)
                {
                    found.Reserved.Add(path + ".station is reserved: station composes its own "
                        + "wrap and it cannot be configured from station.json");
                }
                Scan(e.Value, path + "." + e.Key, found);
            }
        }

        private static void CheckPolicy(object policy, string path, List<string> invalid)
        {
            if (!(Descriptor.GetProp(policy, "budget") is IDictionary<string, object> budget))
            {
                return;
            }
            var unknown = new List<string>();
            foreach (string key in budget.Keys)
            {
                if (-1 == Array.IndexOf(BudgetKeys, key))
                {
                    unknown.Add(key);
                }
            }
            if (0 < unknown.Count)
            {
                unknown.Sort(StringComparer.Ordinal);
                invalid.Add("Unexpected keys at field " + path + ".budget: " + string.Join(", ", unknown));
            }
        }

        // Every nested map and list: a credential one level down is the case
        // a top-level scan misses.
        private static void Scan(object node, string path, Found found)
        {
            if (node is string text)
            {
                Userinfo(text, path, found.Secrets);
                return;
            }
            if (node is IList list)
            {
                for (int i = 0; i < list.Count; i++)
                {
                    Scan(list[i], path + "." + i.ToString(CultureInfo.InvariantCulture), found);
                }
                return;
            }
            if (!(node is IDictionary<string, object> map))
            {
                return;
            }
            foreach (KeyValuePair<string, object> e in map)
            {
                string kpath = path + "." + e.Key;

                if ("feature" == e.Key)
                {
                    found.Reserved.Add(kpath + " is reserved: configure features under the "
                        + "block's own `feature` key, not through `options`");
                    continue;
                }
                if ("secret" == e.Key.ToLowerInvariant())
                {
                    SecretValue(e.Value, kpath, found.Secrets);
                    continue;
                }
                if (CredentialKey(e.Key))
                {
                    found.Secrets.Add(kpath + " is a credential-shaped key: station.json holds "
                        + "secret NAMES, never values (§5.2)");
                    continue;
                }
                Scan(e.Value, kpath, found);
            }
        }

        private static bool CredentialKey(string key)
        {
            string low = NonAlnum.Replace(key.ToLowerInvariant(), "");
            if (-1 != Array.IndexOf(CredentialKeys, low))
            {
                return true;
            }
            string tok = Descriptor.EnvToken(key);
            foreach (string suffix in CredentialSuffix)
            {
                if (tok.EndsWith(suffix, StringComparison.Ordinal))
                {
                    return true;
                }
            }
            return false;
        }

        // One name, or one per credential position.
        private static void SecretNames(object val, string path, Found found)
        {
            if (!(val is IList names))
            {
                SecretValue(val, path, found.Secrets);
                return;
            }
            if (Descriptor.SecretOrdinals.Count < names.Count)
            {
                found.Invalid.Add(path + " lists " + names.Count.ToString(CultureInfo.InvariantCulture)
                    + " secret names, but an instance has at most two credentials (§5.1)");
            }
            for (int index = 0; index < names.Count; index++)
            {
                SecretValue(names[index], path + "." + index.ToString(CultureInfo.InvariantCulture),
                    found.Secrets);
            }
        }

        private static void SecretValue(object val, string path, List<string> secrets)
        {
            if (!(val is string text))
            {
                secrets.Add(path + " must be a secret name (a string), but found " + KindOf(val));
                return;
            }
            if (!Names.ValidName(text))
            {
                secrets.Add(path + " is not a valid sekreto name, so it cannot be a name and "
                    + "must not be a value: " + Descriptor.CanonicalSerialize(text));
                return;
            }
            if (UnbrokenRun.IsMatch(text))
            {
                secrets.Add(path + " contains an unbroken alphanumeric run of " + RunBound
                    + " or more characters, which is not a name anybody writes");
            }
        }

        // The `proxy` feature makes this concrete:
        // `http://user:pass@proxy.internal:8080`. The userinfo is what
        // precedes the authority's last `@`, as a URL parser reads it, and
        // one that does not parse still carries userinfo if it has an `@`.
        private static void Userinfo(string val, string path, List<string> secrets)
        {
            Match head = Authority.Match(val);
            if (!head.Success)
            {
                return;
            }
            string authority = head.Groups[1].Value;
            int at = authority.LastIndexOf('@');
            if (0 >= at || ":" == authority.Substring(0, at))
            {
                return;
            }
            secrets.Add(path + " is a URL carrying userinfo, which puts a credential in the "
                + "config file; use the proxy feature's `fromEnv` option instead (§8.6)");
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
                double d = Convert.ToDouble(v, CultureInfo.InvariantCulture);
                return !double.IsInfinity(d) && d == Math.Floor(d) ? "integer" : "decimal";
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
    }
}

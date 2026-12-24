// station.json loading and profile resolution (station design 3.3, 3.5):
// one total order, identical in every library, pinned by the `instance`
// corpus section. Instances merge as ONE flat left-to-right pass over
// base.api / base.sdk / overlay.api / overlay.sdk, EXCEPT
// secrets.providers, which replaces wholesale - chain order decides
// which store wins, so a positional merge would be actively dangerous
// (design 5.2, 11).
//
// A port of typescript/src/profile.ts, which is canonical.

using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json;

using Voxgig.Sekreto;

using PluginConfig = Voxgig.Plugin.Config;
using PluginException = Voxgig.Plugin.PluginException;
using PluginTypes = Voxgig.Plugin.Types;

namespace Voxgig.Station
{
    public static class Profile
    {
        /// <summary>
        /// The one block key carrying the timing rule: applied AFTER the
        /// merge, never before (design 3.3, 4.2).
        /// </summary>
        public static readonly List<string> MERGE_SENSITIVE = new List<string> { "active" };

        /// <summary>
        /// station.json lookup: cwd upward to the repo root, then
        /// ~/.voxgig/station.json (design 3.5). A repo root is where .git
        /// lives; with no repo the walk stops at the filesystem root.
        /// </summary>
        public static string FindConfigFile(string from)
        {
            string dir = Path.GetFullPath(string.IsNullOrEmpty(from)
                ? Directory.GetCurrentDirectory() : from);

            while (true)
            {
                string candidate = Path.Combine(dir, "station.json");
                if (File.Exists(candidate))
                {
                    return candidate;
                }
                bool atRepoRoot = Directory.Exists(Path.Combine(dir, ".git"))
                    || File.Exists(Path.Combine(dir, ".git"));
                string parent = Path.GetDirectoryName(dir);
                if (atRepoRoot || null == parent || parent == dir)
                {
                    break;
                }
                dir = parent;
            }

            string home = Path.Combine(Attach.Home(), ".voxgig", "station.json");
            return File.Exists(home) ? home : null;
        }

        /// <summary>The parsed station.json, or null when none is found.</summary>
        public static Dictionary<string, object> LoadConfig(string from)
        {
            string file = FindConfigFile(from);
            if (null == file)
            {
                return null;
            }
            // RFC 8259 8.1: the text is UTF-8. A byte order mark stays in
            // the text, where the JSON check refuses it.
            string text;
            try
            {
                text = new UTF8Encoding(false, true).GetString(File.ReadAllBytes(file));
            }
            catch (DecoderFallbackException)
            {
                throw new StationError("station_config_invalid",
                    "station.json at " + file + " is not UTF-8");
            }
            return ParseConfig(text, file);
        }

        /// <summary>
        /// Decodes station.json text; a non-null file names it in a refusal.
        /// A file that is not JSON is a config error, not a raw parser error
        /// escaping open(). Decoders disagree about an unpaired surrogate
        /// escape, which I-JSON forbids, so the text is scanned before it is
        /// decoded. sekreto's Json.Parse never throws, so the BCL parser
        /// validates first to capture the real parser message.
        /// </summary>
        public static Dictionary<string, object> ParseConfig(string text, string file = null)
        {
            string where = "station.json" + (null == file ? "" : " at " + file);
            string literal = UnpairedSurrogate(text);
            if (null != literal)
            {
                throw new StationError("station_config_invalid",
                    where + " has an unpaired surrogate escape in " + literal);
            }
            try
            {
                using (JsonDocument.Parse(text))
                {
                }
            }
            catch (JsonException err)
            {
                throw new StationError("station_config_invalid",
                    where + " is not valid JSON: " + err.Message);
            }
            object parsed = Json.Parse(text);
            if (null != parsed && !(parsed is IDictionary<string, object>))
            {
                Shape.ValidateConfig(parsed);
            }
            return Descriptor.AsMap(parsed);
        }

        // The first closed string literal, quotes included, holding a \u
        // escape for a surrogate that is not half of an escaped pair.
        private static string UnpairedSurrogate(string text)
        {
            int start = -1;
            bool unpaired = false;
            for (int i = 0; i < text.Length; i++)
            {
                char c = text[i];
                if (-1 == start)
                {
                    if ('"' == c)
                    {
                        start = i;
                        unpaired = false;
                    }
                }
                else if ('"' == c)
                {
                    if (unpaired)
                    {
                        return text.Substring(start, i + 1 - start);
                    }
                    start = -1;
                }
                else if ('\\' == c)
                {
                    int unit = EscapedUnit(text, i);
                    if (IsHighSurrogate(unit) && IsLowSurrogate(EscapedUnit(text, i + 6)))
                    {
                        i += 11;
                    }
                    else if (IsHighSurrogate(unit) || IsLowSurrogate(unit))
                    {
                        unpaired = true;
                        i += 5;
                    }
                    else
                    {
                        i++;
                    }
                }
            }
            return null;
        }

        private static int EscapedUnit(string text, int at)
        {
            if (at + 6 > text.Length || '\\' != text[at] || 'u' != text[at + 1])
            {
                return -1;
            }
            int unit = 0;
            for (int k = at + 2; k < at + 6; k++)
            {
                int digit = HexDigit(text[k]);
                if (-1 == digit)
                {
                    return -1;
                }
                unit = unit * 16 + digit;
            }
            return unit;
        }

        private static int HexDigit(char c)
        {
            if ('0' <= c && c <= '9')
            {
                return c - '0';
            }
            if ('a' <= c && c <= 'f')
            {
                return c - 'a' + 10;
            }
            if ('A' <= c && c <= 'F')
            {
                return c - 'A' + 10;
            }
            return -1;
        }

        private static bool IsHighSurrogate(int unit)
        {
            return 0xD800 <= unit && unit <= 0xDBFF;
        }

        private static bool IsLowSurrogate(int unit)
        {
            return 0xDC00 <= unit && unit <= 0xDFFF;
        }

        /// <summary>
        /// Profile selection: the open() option, else VOXGIG_STATION_PROFILE,
        /// else 'default' (design 3.5 - open() opts win over env vars, which
        /// win over station.json).
        /// </summary>
        public static string SelectProfile(string optProfile)
        {
            if (!string.IsNullOrEmpty(optProfile))
            {
                return optProfile;
            }
            string env = Environment.GetEnvironmentVariable("VOXGIG_STATION_PROFILE");
            if (!string.IsNullOrEmpty(env))
            {
                return env;
            }
            return "default";
        }

        // The block defaults, allocated FRESH per application so no two
        // instances ever share one `feature` map. `active` is a real JSON
        // boolean - the corpus compares the serialized value.
        private static Dictionary<string, object> BlockDefaults()
        {
            return new Dictionary<string, object>
            {
                ["active"] = true,
                ["feature"] = new Dictionary<string, object>(),
            };
        }

        /// <summary>
        /// The api half of a ref is the substring before the first `$`, and
        /// an untagged ref IS an api slug (design 3.4).
        ///
        /// LEXICAL, and that is the point: under the old free-form identity
        /// which api an instance used was itself a merged value, so a port
        /// that got the phasing wrong silently picked another api's
        /// defaults.
        /// </summary>
        public static string RefApi(string ref_)
        {
            int at = ref_.IndexOf('$');
            return -1 == at ? ref_ : ref_.Substring(0, at);
        }

        private static SortedDictionary<string, object> Replaces()
        {
            return new SortedDictionary<string, object>(StringComparer.Ordinal)
            {
                ["$MERGE"] = "replace",
            };
        }

        /// <summary>
        /// A block merges shallow, one key at a time (design 3.3): an
        /// overlay's `policy` replaces the base's whole, so an allowlist
        /// cannot widen because two levels merged. Plugin merges its maps
        /// deeply unless the shape says otherwise, so every map-valued block
        /// key replaces, and the suite holds this list to the grammar.
        /// </summary>
        public static readonly IReadOnlyDictionary<string, object> BLOCK_SHAPE =
            new SortedDictionary<string, object>(StringComparer.Ordinal)
            {
                ["options"] = Replaces(),
                ["policy"] = Replaces(),
                ["agent"] = Replaces(),
                ["feature"] = Replaces(),
            };

        // Each block goes to plugin as its options. Plugin's C# port reads a
        // map only as its own SortedDictionary, so the block is laid in one
        // and its values go as they are: plugin hands each back as given. A
        // value that is no map is no block, and contributes nothing.
        private static SortedDictionary<string, object> Blocks(Dictionary<string, object> src)
        {
            SortedDictionary<string, object> out_ = PluginTypes.NewMap();
            foreach (KeyValuePair<string, object> e in src)
            {
                if (e.Value is IDictionary<string, object> block)
                {
                    SortedDictionary<string, object> entry = PluginTypes.NewMap();
                    entry["options"] =
                        new SortedDictionary<string, object>(block, StringComparer.Ordinal);
                    out_[e.Key] = entry;
                }
            }
            return out_;
        }

        // Plugin's document for one profile: `api` blocks are definition
        // defaults, `sdk` blocks instances, and the selected profile the
        // overlay. A null `sdk` map leaves the instances out.
        private static SortedDictionary<string, object> LadderDoc(string pname,
            Dictionary<string, object> baseApi, Dictionary<string, object> baseSdk,
            Dictionary<string, object> overApi, Dictionary<string, object> overSdk)
        {
            SortedDictionary<string, object> over = PluginTypes.NewMap();
            over["default"] = Blocks(overApi);
            if (null != overSdk)
            {
                over["instance"] = Blocks(overSdk);
            }
            SortedDictionary<string, object> profile = PluginTypes.NewMap();
            profile[pname] = over;

            SortedDictionary<string, object> doc = PluginTypes.NewMap();
            doc["default"] = Blocks(baseApi);
            if (null != baseSdk)
            {
                doc["instance"] = Blocks(baseSdk);
            }
            doc["profile"] = profile;
            return doc;
        }

        private static Dictionary<string, object> Ladder(string ref_, string pname,
            SortedDictionary<string, object> doc)
        {
            SortedDictionary<string, object> input = PluginTypes.NewMap();
            input["ref"] = ref_;
            input["shape"] = BLOCK_SHAPE;
            input["profile"] = pname;
            input["doc"] = doc;
            try
            {
                return new Dictionary<string, object>(PluginConfig.ResolveOptions(input));
            }
            catch (PluginException err)
            {
                throw new StationError("station_instance_api", err.Message);
            }
        }

        // Sorted union of the keys of every map argument (plain ordinal
        // order, the same order JS Array.sort gives the canonical port).
        /// <summary>
        /// Each key is what its map is keyed by: an `sdk` key a canonical
        /// ref, an `api` key a name (design 3.1). A key that is neither could
        /// never be reached by the ref an SDK binds under. Every profile is
        /// checked, sorted, so every port reports the same faults in the same
        /// order.
        /// </summary>
        public static void CheckKeys(object config)
        {
            var faults = new List<string>();
            Dictionary<string, object> profiles =
                Descriptor.AsMap(Descriptor.GetProp(config, "profiles"));
            foreach (string pname in MergedKeys(profiles))
            {
                if (!(profiles[pname] is IDictionary<string, object>))
                {
                    continue;
                }
                Dictionary<string, object> prof = Descriptor.AsMap(profiles[pname]);
                string where = "profile \"" + pname + "\" ";

                foreach (string key in MergedKeys(Descriptor.AsMap(prof.GetValueOrDefault("api"))))
                {
                    if (!Station.CheckInstanceName(key))
                    {
                        faults.Add(where + "api \"" + key + "\": an api block is keyed by a name, and "
                            + Station.NameRule + " (§3.1)");
                    }
                }

                foreach (string key in MergedKeys(Descriptor.AsMap(prof.GetValueOrDefault("sdk"))))
                {
                    int cut = key.IndexOf('$');
                    string name = -1 == cut ? key : key.Substring(0, cut);
                    string tag = -1 == cut ? "" : key.Substring(cut + 1);
                    if (!Station.CheckInstanceName(name))
                    {
                        faults.Add(where + "sdk \"" + key + "\": invalid instance name \"" + name
                            + "\": " + Station.NameRule + " (§6.1)");
                    }
                    else if (-1 != cut && 0 == tag.Length)
                    {
                        faults.Add(where + "sdk \"" + key + "\": an empty tag is written without its `$`, "
                            + "so the key is \"" + name + "\" (§6.1)");
                    }
                    else if (!Station.CheckInstanceTag(tag))
                    {
                        faults.Add(where + "sdk \"" + key + "\": invalid instance tag \"" + tag
                            + "\": " + Station.TagRule + " (§6.1)");
                    }
                }
            }
            if (0 < faults.Count)
            {
                throw new StationError("station_instance_api", string.Join("; ", faults));
            }
        }

        private static List<string> MergedKeys(params Dictionary<string, object>[] maps)
        {
            var keys = new SortedSet<string>(StringComparer.Ordinal);
            foreach (Dictionary<string, object> m in maps)
            {
                if (null != m)
                {
                    foreach (string key in m.Keys)
                    {
                        keys.Add(key);
                    }
                }
            }
            return new List<string>(keys);
        }

        /// <summary>
        /// Merge the base profile ('default') with the selected overlay, on
        /// plugin's option ladder.
        ///
        /// Design 3.3's total order for the two block levels, lowest first:
        ///
        ///   base.api[api] + base.sdk[ref] + overlay.api[api] + overlay.sdk[ref]
        ///
        /// PROFILE SPECIFICITY OUTRANKS BLOCK SPECIFICITY, and this is ONE
        /// FLAT LEFT-TO-RIGHT MERGE. It must not be reorganized into
        /// "collapse each namespace, then put instance over api" - that lets
        /// every instance value beat every api value, so a production
        /// `api.stripe.policy` would fail to override a default profile's
        /// `sdk.stripe$test.policy`, silently keeping the wider allowlist in
        /// production.
        ///
        /// `secrets.providers` replaces wholesale, never merges (3.5, 5.2).
        /// Returns { name, providers, api, sdk } as a plain map (the corpus
        /// shape - the `instance` section pins it).
        /// </summary>
        public static Dictionary<string, object> ResolveProfile(object config, string profileName)
        {
            Dictionary<string, object> profiles =
                Descriptor.AsMap(Descriptor.GetProp(config, "profiles"));
            Dictionary<string, object> baseProfile =
                Descriptor.AsMap(profiles.GetValueOrDefault("default"));
            Dictionary<string, object> overlay = "default" == profileName
                ? new Dictionary<string, object>()
                : Descriptor.AsMap(profiles.GetValueOrDefault(profileName));

            object providers = Descriptor.GetProp(overlay.GetValueOrDefault("secrets"), "providers");
            if (null == providers)
            {
                providers = Descriptor.GetProp(baseProfile.GetValueOrDefault("secrets"), "providers");
            }
            if (null == providers)
            {
                providers = new List<object>
                {
                    new Dictionary<string, object> { ["kind"] = "env" },
                };
            }
            if (providers is IList chain)
            {
                providers = chain.Cast<object>().Select(TextValues).ToList();
            }

            Dictionary<string, object> baseApi =
                Descriptor.AsMap(baseProfile.GetValueOrDefault("api"));
            Dictionary<string, object> overApi =
                Descriptor.AsMap(overlay.GetValueOrDefault("api"));
            Dictionary<string, object> baseSdk =
                Descriptor.AsMap(baseProfile.GetValueOrDefault("sdk"));
            Dictionary<string, object> overSdk =
                Descriptor.AsMap(overlay.GetValueOrDefault("sdk"));

            // Plugin raises its own error on a key outside the ref grammar,
            // and a profile resolved without validation must still refuse it
            // as station.
            CheckKeys(config);

            string pname = "default" == profileName ? "" : profileName;

            // The api-level defaults in effect for this profile. A REPORT,
            // not an input to the instance merge below.
            SortedDictionary<string, object> apidoc =
                LadderDoc(pname, baseApi, null, overApi, null);
            var api = new Dictionary<string, object>();
            foreach (string slug in MergedKeys(baseApi, overApi))
            {
                api[slug] = Ladder(slug, pname, apidoc);
            }

            // An api block declares no instance of its own (3.1), so the
            // ref set comes from the two `sdk` maps alone.
            SortedDictionary<string, object> sdkdoc =
                LadderDoc(pname, baseApi, baseSdk, overApi, overSdk);
            var sdk = new Dictionary<string, object>();
            foreach (string ref_ in MergedKeys(baseSdk, overSdk))
            {
                Dictionary<string, object> merged = Ladder(ref_, pname, sdkdoc);

                // Defaults are applied ONCE, to the fully merged instance.
                // Had the overlay block carried a synthesized `active` into
                // the merge, a one-key environment override would silently
                // re-enable an integration the base declared inactive. Key
                // MEMBERSHIP, not truthiness: an explicit false or {}
                // survives.
                foreach (KeyValuePair<string, object> d in BlockDefaults())
                {
                    if (!merged.ContainsKey(d.Key))
                    {
                        merged[d.Key] = d.Value;
                    }
                }

                sdk[ref_] = merged;
            }

            Checksecrets(sdk, profileName);

            return new Dictionary<string, object>
            {
                ["name"] = profileName,
                ["providers"] = providers,
                ["api"] = api,
                ["sdk"] = sdk,
            };
        }

        // sekreto's memory store reads a Dictionary<string, object> alone, and
        // hands a value on in .NET's spelling. A null is no value, and stays one.
        private static object TextValues(object provider)
        {
            if (!(Descriptor.GetProp(provider, "values") is IDictionary held)
                || (held is Dictionary<string, object> map
                    && map.Values.All(value => null == value || value is string)))
            {
                return provider;
            }
            Dictionary<string, object> texts = new Dictionary<string, object>();
            foreach (DictionaryEntry entry in held)
            {
                texts[entry.Key.ToString()] = null == entry.Value ? null : Attach.StringText(entry.Value);
            }
            return new Dictionary<string, object>(Descriptor.AsMap(provider)) { ["values"] = texts };
        }

        // A configured secret name sekreto would reject is caught at
        // profile load, not first request (14 station_secret_name) - and
        // then the DERIVED names are checked for uniqueness, because
        // envtoken is lossy: it collapses any run of non-alphanumerics to
        // `_`, so `stripe$test` and an untagged instance of a `stripe-test`
        // api both derive `stripe_test.apikey` and would silently share one
        // credential.
        //
        // Two instances that EXPLICITLY name one secret are not a collision
        // - that is the shared-key case the api-level `secret` exists for.
        private static void Checksecrets(Dictionary<string, object> sdk, string profileName)
        {
            var refs = new List<string>(sdk.Keys);
            refs.Sort(StringComparer.Ordinal);

            foreach (string ref_ in refs)
            {
                object secret = Descriptor.GetProp(sdk[ref_], "secret");
                if (null != secret)
                {
                    Descriptor.CheckSecret(secret,
                        "profile \"" + profileName + "\" sdk \"" + ref_ + "\": ");
                }
            }

            // Every first name before any second, so a collision of first
            // names reads the same whatever the second names hold.
            var seen = new Dictionary<string, (string Ref, int Index, bool Derived)>();
            for (int index = 0; index < Descriptor.SecretOrdinals.Count; index++)
            {
                foreach (string ref_ in refs)
                {
                    string written =
                        Descriptor.WrittenSecret(Descriptor.GetProp(sdk[ref_], "secret"), index);
                    bool derived = null == written;
                    string name = written ?? Descriptor.SecretnameDefault(ref_, index);

                    bool haveprior = seen.TryGetValue(name,
                        out (string Ref, int Index, bool Derived) prior);
                    if (haveprior && (derived || prior.Derived))
                    {
                        throw new StationError("station_secret_collision", prior.Ref == ref_
                            ? "profile \"" + profileName + "\": instance \"" + ref_ + "\" resolves "
                                + "both its credentials to secret name \"" + name + "\", so they "
                                + "would be one value; name the second explicitly too, as a list (§5.1)"
                            : "profile \"" + profileName + "\": instances "
                                + CredentialOf(prior.Ref, prior.Index) + " and "
                                + CredentialOf(ref_, index) + " both resolve to secret name \""
                                + name + "\", so they would share one credential; name it "
                                + "explicitly on each, or at the api level to share it "
                                + "deliberately (§5.1)");
                    }
                    if (!haveprior)
                    {
                        seen[name] = (ref_, index, derived);
                    }
                }
            }
        }

        private static string CredentialOf(string ref_, int index)
        {
            return "\"" + ref_ + "\"" + (0 == index ? "" : " (second credential)");
        }

        /// <summary>The block that governs an instance: its own, else its api's.</summary>
        public static Dictionary<string, object> BlockOf(
            Dictionary<string, object> profile, string ref_)
        {
            object own = Descriptor.GetProp(profile.GetValueOrDefault("sdk"), ref_);
            if (own is IDictionary<string, object>)
            {
                return Descriptor.AsMap(own);
            }
            return Descriptor.AsMap(
                Descriptor.GetProp(profile.GetValueOrDefault("api"), RefApi(ref_)));
        }

        /// <summary>
        /// 3.5 for a named instance: the block's `options`, then its `base`
        /// (steps 3-6), under the caller's options (step 9), per top-level key.
        /// </summary>
        public static Dictionary<string, object> InstanceOptions(
            Dictionary<string, object> block, object opts)
        {
            var out_ = new Dictionary<string, object>(
                Descriptor.AsMap(Descriptor.GetProp(block, "options")));
            object base_ = Descriptor.GetProp(block, "base");
            if (null != base_)
            {
                out_["base"] = base_;
            }
            foreach (KeyValuePair<string, object> entry in Descriptor.AsMap(opts))
            {
                out_[entry.Key] = entry.Value;
            }
            return out_;
        }
    }
}

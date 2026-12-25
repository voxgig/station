// The station library core (station design D1): fully functional
// in-process with no other component running, and attached to the local
// proxy (D2) when one answers. `require` fails on the operation path while
// none is attached (design 2.1/14), and `auto` degrades to solo with one
// warning event.
//
// A port of typescript/src/Station.ts + adapter.ts, which are canonical.
// C# is an inverted-binding target (design 3.1): the app constructs the
// SDK through its existing generated constructor and hands it
// station-built options - `new SolardemoSDK(st.Options())` - so this
// library has no Connect(SDK)/Adopt(SDK) sugar. The generated station
// feature reads the handle from its feature options and delegates to
// FeatureBinding() during construction, exactly as the ts/js adapters
// delegate to their library's featureBinding. Nothing is written into an
// SDK's options after construction (design 3.6). The typed transport wrap
// itself is installed by the generated adapter (the library cannot see a
// generated FetcherFunc type); everything the wrap DOES lives here.

using System;
using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

using Refs = Voxgig.Plugin.Refs;

namespace Voxgig.Station
{
    public partial class Station
    {
        /// <summary>The inner transport a station wrap delegates to.</summary>
        public delegate object TransportFunc(string fullurl, Dictionary<string, object> fetchdef);

        private static Station ambient = null;
        private static string ambientOpts = null;
        private static readonly object AmbientGate = new object();

        private static long corrSeq = 0;

        // Operations PrePoint opened and no terminal stage has closed yet.
        private readonly ConcurrentDictionary<string, bool> openOps =
            new ConcurrentDictionary<string, bool>();

        // Station wraps installed on any client's transport slot,
        // process-wide: the C# spelling of the ts `__station__` marker (a
        // delegate cannot carry a property). ConditionalWeakTable is a weak
        // identity set, so dead clients do not pin their wraps.
        private static readonly ConditionalWeakTable<object, object> Marked =
            new ConditionalWeakTable<object, object>();

        private sealed class PluginEntry
        {
            public string Slug;
            public Dictionary<string, object> Descriptor;
            public string Rung;
            public object Client;
            public List<string> Warnings;
            public string Secretname;
            // One per credential position (design 5.1): Basic's password is the second.
            public List<string> Secretnames;
            public Construct.Place Place;
        }

        /// <summary>
        /// What a construction through station leaves in the station entry
        /// of the SDK's options. It carries nothing a printout could show:
        /// what construction took out waits in the station, keyed by this
        /// handle, for the registration that names the instance (design 3.6).
        /// </summary>
        public sealed class Handle
        {
            internal readonly Station Station;

            internal Handle(Station station)
            {
                Station = station;
            }
        }

        private sealed class Pending
        {
            public readonly Dictionary<string, object> Taken;
            public readonly bool Named;

            public Pending(Dictionary<string, object> taken, bool named)
            {
                Taken = taken;
                Named = named;
            }
        }

        private readonly ConditionalWeakTable<Handle, Pending> pending =
            new ConditionalWeakTable<Handle, Pending>();

        private readonly Dictionary<string, object> opts;

        // The config as written: FeaturesOf() reads each feature's level from it.
        private readonly object raw;

        private readonly Dictionary<string, object> profile;
        private readonly SecretBroker broker;
        private readonly EventBuffer buffer;
        private readonly Dictionary<string, PluginEntry> registry =
            new Dictionary<string, PluginEntry>();
        private readonly bool requireProxy;
        private readonly string proxyMode;
        private readonly ProxyLink link;
        private readonly ConcurrentDictionary<string, bool> warned =
            new ConcurrentDictionary<string, bool>();
        // Bodies counted as the SDK reads them; each one's event waits for its end.
        private readonly List<CountedBody> waiting = new List<CountedBody>();
        private readonly Dictionary<string, List<CountedBody>> pendingOf =
            new Dictionary<string, List<CountedBody>>();
        private bool closed = false;
        private readonly object gate = new object();

        /// <summary>
        /// Ambient instance (design 10.2): Open() is the idempotent
        /// process-wide singleton; a second Open() with conflicting options
        /// is an error; `new Station(opts)` stays isolated for tests and
        /// multi-tenant hosts. Open() is non-blocking - solo involves no
        /// network, and the deferred proxy probe must never change that.
        /// </summary>
        public static Station Open()
        {
            return Open(null);
        }

        public static Station Open(Dictionary<string, object> opts)
        {
            string key = Descriptor.CanonicalSerialize(
                null == opts ? new Dictionary<string, object>() : opts);
            lock (AmbientGate)
            {
                if (null != ambient)
                {
                    if (key != ambientOpts)
                    {
                        throw new StationError("station_open_conflict",
                            "Station.Open() was already called with different options");
                    }
                    return ambient;
                }
                ambient = new Station(opts);
                ambientOpts = key;
                return ambient;
            }
        }

        /// <summary>
        /// The ambient instance, or null - never creates one. The generated
        /// station feature binds through this when no explicit handle rides
        /// its options (design 3.1: binding is never implicit; only Open()
        /// creates the ambient instance).
        /// </summary>
        public static Station Current()
        {
            lock (AmbientGate)
            {
                return ambient;
            }
        }

        /// <summary>Test seam: drop the ambient instance.</summary>
        public static void Reset()
        {
            lock (AmbientGate)
            {
                ambient = null;
                ambientOpts = null;
            }
        }

        /// <summary>
        /// Resolve the station a feature activation binds to: an explicit
        /// handle in the feature options (st.Options() passes one), else the
        /// ambient instance. No station open -> null: an activated feature
        /// with no opened station is an inert no-op that emits nothing and
        /// fails nothing (design 3.1).
        /// </summary>
        public static Station From(object fopts)
        {
            object given = Descriptor.GetProp(fopts, "station");
            if (given is Handle handle)
            {
                return handle.Station;
            }
            if (given is Station station)
            {
                return station;
            }
            return Current();
        }

        public Station() : this(null)
        {
        }

        public Station(Dictionary<string, object> opts)
        {
            this.opts = null == opts ? new Dictionary<string, object>() : opts;

            object config = this.opts.ContainsKey("config")
                ? this.opts["config"]
                : Profile.LoadConfig(Text(this.opts.GetValueOrDefault("folder")));

            if (null != config)
            {
                Shape.ValidateConfig(Shape.NormalizeConfig(config));
            }

            raw = config;
            profile = Profile.ResolveProfile(config,
                Profile.SelectProfile(Text(this.opts.GetValueOrDefault("profile"))));
            broker = new SecretBroker(profile["providers"]);
            buffer = new EventBuffer();

            string proxy = Text(this.opts.GetValueOrDefault("proxy")) ?? "auto";
            requireProxy = "require" == proxy;
            proxyMode = "off" == proxy || "require" == proxy ? proxy : "auto";

            // The probe runs in the background (design 2.1); absence degrades
            // to solo with a warning naming the cause (design 14), and
            // `require` fails each operation instead.
            if ("off" != proxy)
            {
                bool require = requireProxy;
                string root = Text(this.opts.GetValueOrDefault("folder"));
                link = new ProxyLink(proxy, cause => Warn(null, require
                    ? "proxy not attached (" + cause + "); every operation fails station_no_proxy until it is"
                    : "proxy absent (" + cause + "); running solo"),
                    Attach.AppName(root ?? ".", Attach.MainName()));
                buffer.Tap(ev => link.QueueEvent(ev, Text(ev.GetValueOrDefault("plugin"))));
            }

            WarnPackages();
        }

        // --- instance refs (design 6.1) ---

        internal const string NameRule =
            "a name starts with a letter or `@` and uses `[a-zA-Z0-9.~_-/]`, max 1024";

        internal const string TagRule = "a tag uses `[a-zA-Z0-9.~_-]`, max 1024";

        public static bool CheckInstanceName(object name)
        {
            return Refs.CheckName(name);
        }

        public static bool CheckInstanceTag(object tag)
        {
            return Refs.CheckTag(tag);
        }

        /// <summary>
        /// Validate a ref against the joint grammar and return its canonical
        /// spelling: a trailing `$` (empty tag) is never kept, so `stripe$`
        /// and `stripe` are one registry key rather than two.
        /// </summary>
        public static string CheckRef(string ref_)
        {
            int cut = ref_.IndexOf('$');
            string name = -1 == cut ? ref_ : ref_.Substring(0, cut);
            string tag = -1 == cut ? "" : ref_.Substring(cut + 1);
            if (!CheckInstanceName(name))
            {
                throw new StationError("station_instance_api",
                    "invalid instance name \"" + name + "\" in ref \"" + ref_ + "\": "
                    + NameRule + " (§6.1)");
            }
            if (!CheckInstanceTag(tag))
            {
                throw new StationError("station_instance_api",
                    "invalid instance tag \"" + tag + "\" in ref \"" + ref_ + "\": "
                    + TagRule + " (§6.1)");
            }
            return 0 == tag.Length ? name : ref_;
        }

        private static string CheckApi(string api, string ref_)
        {
            if (Profile.RefApi(ref_) != api)
            {
                throw new StationError("station_instance_api",
                    "instance \"" + ref_ + "\" names api \"" + Profile.RefApi(ref_)
                    + "\", but the SDK passed is api \"" + api
                    + "\"; `as` is a tag, not a free name (§6.1)");
            }
            return ref_;
        }

        /// <summary>
        /// The instance a binding registers as. `as` is a tag, not a free
        /// name: the api comes from the SDK being built, so the ref is
        /// `api$tag`, and a full ref must name that api. A `$`-less `as` is
        /// always a tag. With no name at all the instance is the SLUG, a
        /// name and never a ref.
        /// </summary>
        public static string InstanceRef(string api, object fopts)
        {
            string explicit_ = FirstNonEmpty(Text(Descriptor.GetProp(fopts, "instance")));
            if (null != explicit_)
            {
                return CheckRef(CheckApi(api, explicit_));
            }

            string as_ = FirstNonEmpty(Text(Descriptor.GetProp(fopts, "as")));
            if (null == as_)
            {
                if (!CheckInstanceName(api))
                {
                    throw new StationError("station_instance_api",
                        "invalid instance name \"" + api + "\": " + NameRule + " (§6.1)");
                }
                return api;
            }

            return CheckRef(-1 == as_.IndexOf('$') ? api + "$" + as_ : CheckApi(api, as_));
        }

        /// <summary>
        /// The ref a caller names before construction: an explicit instance,
        /// or an `as` that is a full ref. A bare tag needs the SDK's api, and
        /// an invalid name is left for registration to refuse.
        /// </summary>
        public static string NamedRef(object fopts)
        {
            string name = FirstNonEmpty(Text(Descriptor.GetProp(fopts, "instance")));
            if (null == name && Descriptor.GetProp(fopts, "as") is string as_
                && as_.Contains('$'))
            {
                name = as_;
            }
            if (null == name)
            {
                return null;
            }
            try
            {
                return CheckRef(name);
            }
            catch (StationError)
            {
                return null;
            }
        }

        // --- inverted binding (design 3.1) ---

        /// <summary>
        /// Build the plain options map a generated constructor already
        /// accepts (design 3.6): the caller's options less every credential,
        /// the block's options and base where the instance is named, the
        /// placeholder where its descriptor is known too, and the station
        /// activation entry carrying a handle to this construction.
        ///
        /// The instance name is optional and leading (6.1): the named
        /// instance - the leading name, else a top-level `instance` or
        /// full-ref `as`, else the station entry's own - is constructed with
        /// its block's `options` and `base` under the caller's options, one
        /// top-level key at a time (3.5). Unnamed, the profile's base is
        /// applied at binding time, when the slug is known.
        /// </summary>
        public Dictionary<string, object> Options()
        {
            return Options(null, null);
        }

        public Dictionary<string, object> Options(Dictionary<string, object> extra)
        {
            return Options(null, extra);
        }

        public Dictionary<string, object> Options(string instance,
            Dictionary<string, object> extra)
        {
            Dictionary<string, object> given =
                null == extra ? new Dictionary<string, object>() : extra;

            var names = new Dictionary<string, object>();
            foreach (string key in new[] { "as", "instance" })
            {
                if (given.TryGetValue(key, out object val) && null != val)
                {
                    names[key] = val;
                }
            }
            if (!string.IsNullOrEmpty(instance))
            {
                names["instance"] = instance;
            }

            var named = StationEntryOf(given.GetValueOrDefault("feature"));
            foreach (KeyValuePair<string, object> name in names)
            {
                named[name.Key] = name.Value;
            }
            string ref_ = NamedRef(named);
            Dictionary<string, object> merged = null == ref_
                ? given
                : Profile.InstanceOptions(BlockFor(ref_), given);

            var sdkopts = new Dictionary<string, object>(merged);
            sdkopts.Remove("as");
            sdkopts.Remove("instance");

            IDictionary<string, object> auth = null;
            string placeholder = "";
            if (null != ref_)
            {
                placeholder = SecretBroker.PlaceholderFor(ref_);
                auth = FactoryTable.FactoryFor(Profile.RefApi(ref_))?.Descriptor
                    .GetValueOrDefault("auth") as IDictionary<string, object>;
            }
            Construct.Stripped stripped = Construct.Strip(auth, null != auth, sdkopts, placeholder);

            var handle = new Handle(this);
            pending.AddOrUpdate(handle, new Pending(stripped.Taken, null != ref_));

            var entry = StationEntryOf(stripped.Options.GetValueOrDefault("feature"));
            entry["active"] = true;
            entry["station"] = handle;
            // The entry rides in options an app may print: it keeps no credential.
            entry["calleropts"] = stripped.Calleropts;
            foreach (KeyValuePair<string, object> name in names)
            {
                entry[name.Key] = name.Value;
            }
            var out_ = new Dictionary<string, object>(stripped.Options);
            out_["feature"] = WithStation(out_.GetValueOrDefault("feature"), entry);

            return out_;
        }

        // sdkgen's ordered form of options.feature is a list of named entries.
        internal static Dictionary<string, object> StationEntryOf(object feature)
        {
            if (!(feature is IList list))
            {
                return new Dictionary<string, object>(
                    Descriptor.AsMap(Descriptor.GetProp(feature, "station")));
            }
            foreach (object f in list)
            {
                if ("station".Equals(Descriptor.GetProp(f, "name")))
                {
                    var own = new Dictionary<string, object>(Descriptor.AsMap(f));
                    own.Remove("name");
                    return own;
                }
            }
            return new Dictionary<string, object>();
        }

        // A list is init order as given, so station takes its pinned place itself.
        internal static object WithStation(object feature, Dictionary<string, object> entry)
        {
            if (!(feature is IList list))
            {
                var fmap = new Dictionary<string, object>(Descriptor.AsMap(feature));
                fmap["station"] = entry;
                return fmap;
            }
            var rest = new List<object>();
            foreach (object f in list)
            {
                if (!"station".Equals(Descriptor.GetProp(f, "name")))
                {
                    rest.Add(f);
                }
            }
            int at = rest.FindIndex(f => "test".Equals(Descriptor.GetProp(f, "name"))) + 1;
            var named = new Dictionary<string, object> { ["name"] = "station" };
            foreach (KeyValuePair<string, object> kv in entry)
            {
                named[kv.Key] = kv.Value;
            }
            rest.Insert(at, named);
            return rest;
        }

        // --- the binding seam (design 3, called by the generated adapter) ---

        /// <summary>
        /// The station side of the plugin contract (design 3), in ONE place -
        /// the C# spelling of the ts library's featureBinding(). The
        /// generated StationFeature calls it from Init() with the pieces the
        /// library cannot reach through generated types: the client handle,
        /// the feature names in add order, the current transport slot value,
        /// the embedded config, the resolved options, and its own feature
        /// options.
        ///
        /// Registration at init, wrap position verified, what construction
        /// took out settled (design 3.6), returns the binding - or null when
        /// this client is already bound (same construction, second arrival
        /// must no-op; a genuinely second client of the same SDK class still
        /// fails the slug check, design 10.2). It writes nothing into the
        /// SDK's options.
        /// </summary>
        public Dictionary<string, object> FeatureBinding(object client,
            IList<string> featureNames, object currentTransport,
            Dictionary<string, object> config, Dictionary<string, object> options,
            Dictionary<string, object> fopts)
        {
            lock (gate)
            {
                if (null != BoundEntry(client))
                {
                    return null;
                }

                // Position guard (design 3.3): the wrap must sit immediately
                // outside the base transport - inside retry/cache/ratelimit -
                // or its http events stop being wire truth. Position in
                // client.Features IS init order, so verify it and fail
                // loudly. One C#-specific adjustment: the generated
                // MakeFeature's default case absorbs an unknown activation
                // name as an inert BaseFeature (Name "base") instead of
                // throwing, so a stray "base" entry can sit anywhere in the
                // list without wrapping anything - expected position is
                // computed from the list with those inert slots skipped, not
                // from raw adjacency.
                var names = new List<string>();
                foreach (string name in featureNames)
                {
                    if ("base" != name)
                    {
                        names.Add(name);
                    }
                }
                int self = names.IndexOf("station");
                int testAt = names.IndexOf("test");
                int expected = 0 > testAt ? 0 : testAt + 1;
                if (self != expected)
                {
                    throw new StationError("station_wrap_order",
                        "station must init immediately after the base transport; "
                        + "feature order is [" + string.Join(", ", featureNames) + "]");
                }

                Descriptor.Normalized normalized = Descriptor.NormalizeDescriptor(
                    config, null == options ? null : options.GetValueOrDefault("feature"));
                Dictionary<string, object> descriptor = normalized.Descriptor;

                // Design 7.5: the instance named before construction rides
                // the feature options; a bare binding is the descriptor slug.
                string slug = InstanceRef((string)descriptor["slug"], fopts);

                if (registry.ContainsKey(slug))
                {
                    throw new StationError("station_bound_twice",
                        "instance \"" + slug + "\" is already registered; binding one "
                        + "client twice is an error (§10.2)");
                }

                Dictionary<string, object> profilePlugin = BlockFor(slug);
                Dictionary<string, object> auth = Descriptor.AsMap(descriptor["auth"]);
                string declared = DeclaredRef(slug);
                object option = Descriptor.SecretOption(declared, Descriptor.GetProp(fopts, "secret"));
                string rung = Construct.RungOf(auth, Construct.SwitchedOff(options),
                    profilePlugin.GetValueOrDefault("resolve"));

                // Secret name precedence: the feature option (in-code, design
                // 9 config.options.secret) replaces the profile's names whole,
                // and a position neither names takes the instance-derived
                // default (an untagged instance's is the descriptor's own).
                var secretnames = new List<string>();
                if ("none" != rung)
                {
                    List<string> ids = Construct.CredentialOptions(auth);
                    for (int i = 0; i < ids.Count; i++)
                    {
                        secretnames.Add(Descriptor.SecretnameOf(declared, i,
                            profilePlugin.GetValueOrDefault("secret"), option));
                    }
                }

                var binding = new Dictionary<string, object>();
                binding["plugin"] = slug;
                if ("none" != rung)
                {
                    binding["placeholder"] = SecretBroker.PlaceholderFor(slug);
                    binding["secretname"] = secretnames[0];
                }
                binding["rung"] = rung;

                registry[slug] = new PluginEntry
                {
                    Slug = slug,
                    Descriptor = descriptor,
                    Rung = rung,
                    Client = client,
                    Warnings = normalized.Warnings,
                    Secretname = 0 == secretnames.Count ? null : secretnames[0],
                    Secretnames = secretnames,
                    Place = Construct.PlaceOf(auth, options, rung),
                };
                link?.Bind(slug, descriptor, declared);

                foreach (string warning in normalized.Warnings)
                {
                    Warn(slug, warning);
                }
                SettleCredentials(slug, auth, options, rung,
                    Descriptor.GetProp(fopts, "station") is Handle handle
                        && pending.TryGetValue(handle, out Pending took) ? took : null);
                var ev = Event("construct", slug, null);
                ev["meta"] = new Dictionary<string, object>
                {
                    ["name"] = descriptor["name"],
                    ["version"] = descriptor["version"],
                    ["rung"] = rung,
                };
                Emit(ev);

                // Double-wrap guard: a station wrap already on the transport
                // slot means another Station instance bound this client (the
                // same instance no-ops above).
                if (IsStationTransport(currentTransport))
                {
                    throw new StationError("station_bound_twice",
                        "plugin \"" + slug + "\" already carries a station wrap");
                }

                return binding;
            }
        }

        // What construction took out, now that the instance is known, and
        // what the SDK's options still hold: one warning for each (design 3.6).
        private void SettleCredentials(string slug, Dictionary<string, object> auth,
            Dictionary<string, object> options, string rung, Pending took)
        {
            string placeholder = SecretBroker.PlaceholderFor(slug);
            Construct.Classified classified = Construct.Classify(auth, took?.Taken, options,
                placeholder, rung);
            List<string> ids = Construct.CredentialOptions(auth);

            var hoisted = new List<string>(classified.Hoisted.Keys);
            foreach (string option in hoisted)
            {
                broker.Hoist(slug, classified.Hoisted[option], ids.IndexOf(option));
            }
            if (0 < hoisted.Count)
            {
                Warn(slug, "a resident credential [" + string.Join(", ", hoisted) + "] was hoisted "
                    + "out of the SDK's options into the broker, for instance \"" + slug + "\", "
                    + "which places it on each request; prefer configuring the secret name and "
                    + "letting sekreto resolve it");
            }

            foreach (string option in classified.Kept)
            {
                broker.Hold(Attach.StringText(Construct.OptionValue(options, option)));
            }
            // The SDK sends a Basic pair it keeps as one value, which neither half matches.
            if ("basic".Equals(auth.GetValueOrDefault("kind")) && 0 < ids.Count
                && classified.Kept.Contains(ids[0]))
            {
                string second = 1 < ids.Count && classified.Kept.Contains(ids[1])
                    ? Attach.StringText(Construct.OptionValue(options, ids[1])) : "";
                broker.Hold(SecretBroker.BasicComposite(
                    Attach.StringText(Construct.OptionValue(options, ids[0])), second));
            }
            var found = new List<string>();
            if (0 < classified.Kept.Count)
            {
                found.Add("the SDK's options [" + string.Join(", ", classified.Kept) + "] hold a "
                    + "credential station did not put there, which the SDK places itself and "
                    + "station holds only to scrub"
                    + ("hmac".Equals(auth.GetValueOrDefault("kind"))
                        ? ", since station does not hold an hmac key" : ""));
            }
            if (0 < classified.Dropped.Count)
            {
                found.Add("construction took [" + string.Join(", ", classified.Dropped) + "] out of "
                    + "the SDK's options, and instance \"" + slug + "\" does not use them");
            }
            if (0 == found.Count)
            {
                return;
            }
            string fix = null == took
                ? "; construct the SDK through station to have it hold the credential"
                : took.Named ? ""
                    : "; pass { instance: \"" + slug + "\" } to name the instance before construction";
            Warn(slug, string.Join("; ", found) + fix);
        }

        /// <summary>
        /// Design 16: an entity operation the allowlist does not admit,
        /// refused before its request. The generated feature calls this from
        /// PrePoint and puts the error where the SDK's point selection
        /// short-circuits; null admits the operation.
        /// </summary>
        public StationError Refused(string slug, Allow.OpRef op, string corr)
        {
            object policy = Descriptor.GetProp(BlockFor(slug).GetValueOrDefault("policy"), "allow");
            if (null == policy || null == op || null == op.Entity)
            {
                return null;
            }
            string code = Allow.AllowCheck(policy, op, null);
            if ("ok" == code)
            {
                return null;
            }
            StationError err = Allow.AllowRefusal(code, slug, op, null);
            EmitErr(slug, corr, err);
            return err;
        }

        /// <summary>Test seam: hold a credential for an instance at its position, as construction would.</summary>
        public void Hoist(string slug, string value, int index = 0)
        {
            broker.Hoist(slug, value, index);
        }

        // A Basic credential is placed as one value, its second empty where
        // no store has it (design 5.3).
        private string CredentialOf(PluginEntry entry)
        {
            string first = broker.Value(entry.Slug, entry.Secretname, 0);
            if (!"basic".Equals(Descriptor.GetProp(entry.Descriptor.GetValueOrDefault("auth"), "kind")))
            {
                return first;
            }
            string second = "";
            if (1 < entry.Secretnames.Count)
            {
                try
                {
                    second = broker.Value(entry.Slug, entry.Secretnames[1], 1);
                }
                catch (StationError err) when ("station_secret_no_value" == err.Code)
                {
                }
            }
            string composite = SecretBroker.BasicComposite(first, second);
            broker.Hold(composite);
            return composite;
        }

        // A request whose SDK placed its own credential needs no value (design 3.6).
        private static bool Carries(string placeholder, string fullurl,
            Dictionary<string, object> def)
        {
            return SecretBroker.Holds(fullurl, Descriptor.AsMap(def.GetValueOrDefault("headers")),
                    placeholder)
                || (def.GetValueOrDefault("url") is string defurl
                    && SecretBroker.Holds(defurl, null, placeholder));
        }

        // Design 5.3: the placeholder where the SDK placed no credential, in the copy.
        private static (string Url, Dictionary<string, object> Def) Filled(PluginEntry entry,
            string fullurl, Dictionary<string, object> def)
        {
            if (null == entry || "none" == entry.Rung || null == entry.Place)
            {
                return (fullurl, def);
            }
            SecretBroker.Filled out_ = SecretBroker.Fill(entry.Place,
                SecretBroker.PlaceholderFor(entry.Slug), fullurl,
                def.GetValueOrDefault("url") as string,
                Descriptor.AsMap(def.GetValueOrDefault("headers")));
            var sent = new Dictionary<string, object>(def);
            sent["headers"] = out_.Headers;
            if (null != out_.Defurl)
            {
                sent["url"] = out_.Defurl;
            }
            return (out_.Url, sent);
        }

        /// <summary>Record a transport wrap so the double-wrap guard can spot it.</summary>
        public void MarkTransport(object wrap)
        {
            if (null != wrap)
            {
                Marked.TryAdd(wrap, wrap);
            }
        }

        /// <summary>Is this transport slot value a station wrap (any instance's)?</summary>
        public bool IsStationTransport(object transport)
        {
            return null != transport && Marked.TryGetValue(transport, out object _);
        }

        /// <summary>A fresh per-operation correlation id (design 3 item 3).</summary>
        public string NextCorr()
        {
            string corr = "c" + Interlocked.Increment(ref corrSeq)
                .ToString(CultureInfo.InvariantCulture);
            openOps[corr] = true;
            return corr;
        }

        private PluginEntry BoundEntry(object client)
        {
            foreach (PluginEntry entry in registry.Values)
            {
                if (ReferenceEquals(entry.Client, client))
                {
                    return entry;
                }
            }
            return null;
        }

        // --- the transport middleware (design 3.3, 5.3) ---

        /// <summary>
        /// The station middleware body, called by the generated wrap on every
        /// request: policy, routing, injection with copy-on-inject, and the
        /// http event. `live` is whether the base transport is the real one
        /// (mock modes ride through untouched, so real credentials never
        /// enter in-memory mock stores, design 3.3); `corr` is the
        /// per-operation id the hook bridge planted, null on the
        /// Direct()/Graphql() path.
        /// </summary>
        public object Transport(string slug, string fullurl,
            Dictionary<string, object> fetchdef, bool live, string corr,
            TransportFunc inner)
        {
            return Transport(slug, fullurl, fetchdef, live, corr, false, inner);
        }

        /// <summary>
        /// As above, for an SDK that reads a success body as a stream when
        /// `streams` is set: an answer relayed by the proxy comes back as one
        /// too. Neither says which operation the request belongs to, so an
        /// `allow.op` list refuses it (design 16).
        /// </summary>
        public object Transport(string slug, string fullurl,
            Dictionary<string, object> fetchdef, bool live, string corr,
            bool streams, TransportFunc inner)
        {
            StationError err = Allow.UnnamedOpRefusal(
                Descriptor.GetProp(BlockFor(slug).GetValueOrDefault("policy"), "allow"), slug);
            if (null != err)
            {
                EmitErr(slug, corr, err);
                throw err;
            }
            return Transport(slug, fullurl, fetchdef, live, corr, streams, null, inner);
        }

        /// <summary>
        /// As above, for the operation the request belongs to, which the
        /// allowlist checks (design 16). Null checks the method alone.
        /// </summary>
        public object Transport(string slug, string fullurl,
            Dictionary<string, object> fetchdef, bool live, string corr,
            bool streams, Allow.OpRef op, TransportFunc inner)
        {
            Settle(corr);
            PluginEntry entry;
            lock (gate)
            {
                entry = registry.GetValueOrDefault(slug);
            }
            string rung = null == entry ? "none" : entry.Rung;
            Dictionary<string, object> profilePlugin = BlockFor(slug);

            // Design 16: the allowlist, in every mode, before every other check.
            object policy = Descriptor.GetProp(profilePlugin.GetValueOrDefault("policy"), "allow");
            if (null != policy)
            {
                string method = Text(fetchdef.GetValueOrDefault("method"));
                method = string.IsNullOrEmpty(method) ? "GET" : method;
                string code = Allow.AllowCheck(policy, op, method);
                if ("ok" != code)
                {
                    StationError err = Allow.AllowRefusal(code, slug, op, method);
                    EmitErr(slug, corr, err);
                    throw err;
                }
            }

            // Fail-closed means traffic (design 2.1): under `require` every
            // operation waits, bounded, for attachment - the operation path,
            // never the constructor.
            if (requireProxy && null != Routed(rung, live).Raise)
            {
                throw NoProxyRequire(slug, corr);
            }

            // Policy mode (design 16): `block` is the kill switch, and record,
            // replay and mock need a proxy that serves them, so each fails
            // closed here.
            object mode = Descriptor.GetProp(profilePlugin.GetValueOrDefault("policy"), "mode");
            if (null != mode && !"live".Equals(mode) && live)
            {
                var refused = "block".Equals(mode)
                    ? new StationError("station_blocked", "egress denied: plugin \"" + slug
                        + "\" is policy mode \"block\", the kill switch (§16)")
                    : new StationError("station_no_proxy", "policy mode \"" + mode
                        + "\" for plugin \"" + slug + "\" needs " + (null != link && link.IsAttached
                            ? "a proxy that serves it, and the attached one does not"
                            : "an attached proxy, and none is attached"));
                EmitErr(slug, corr, refused);
                throw refused;
            }

            // Egress policy (design 16), solo half: the hosts allowlist is
            // enforced at the seam every request crosses. When a policy is
            // present, redirects come back manual - a 3xx is a response like
            // any other, so a Location off the allowlist cannot pull an
            // automatic credentialed follow-up to an unapproved host (design
            // 8.2's rule, applied at the library seam).
            object hosts = Descriptor.GetProp(profilePlugin.GetValueOrDefault("policy"), "hosts");
            if (hosts is IList<object> allowed && live)
            {
                string hostname = PolicyHostname(fullurl);
                if (!allowed.Contains(hostname))
                {
                    var denied = new StationError("station_host_allow",
                        "egress to \"" + hostname + "\" denied by the hosts policy of "
                        + "plugin \"" + slug + "\"");
                    EmitErr(slug, corr, denied);
                    throw denied;
                }
            }

            Dictionary<string, object> senddef = fetchdef;
            if (hosts is IList<object> && live)
            {
                senddef = new Dictionary<string, object>(senddef);
                senddef["redirect"] = "manual";
            }

            Attach.Decision next = Routed(rung, live);
            if (null != next.Raise)
            {
                throw requireProxy ? NoProxyRequire(slug, corr) : NoProxyR2(slug, corr);
            }
            if ("forward" == next.Then && null != link)
            {
                return ViaProxy(slug, entry, inner, streams, corr, fullurl, senddef);
            }
            return Direct(slug, entry, inner, live, corr, fullurl, senddef);
        }

        // A lost proxy is probed again first (station-attach.md §6), and an
        // operation that must wait for the probe waits once.
        private Attach.Decision Routed(string rung, bool live)
        {
            if (null == link)
            {
                return Attach.Route(proxyMode, "off", rung, live);
            }
            link.Poke();
            Attach.Decision first = Attach.Route(proxyMode, link.LinkState(false), rung, live);
            if ("wait" != first.Then)
            {
                return first;
            }
            link.Attached(Attach.AttachWait);
            return Attach.Route(proxyMode, link.LinkState(true), rung, live);
        }

        private StationError NoProxyRequire(string slug, string corr)
        {
            var err = new StationError("station_no_proxy",
                "proxy: \"require\" is set and no proxy is attached" + CauseOf());
            EmitErr(slug, corr, err);
            return err;
        }

        // Design 14: an R2 instance never falls back to the library's own chain.
        private StationError NoProxyR2(string slug, string corr)
        {
            var err = new StationError("station_no_proxy",
                "instance \"" + slug + "\" resolves its secret through the proxy "
                + "(resolve: proxy), and no proxy is attached" + CauseOf());
            EmitErr(slug, corr, err);
            return err;
        }

        private string CauseOf()
        {
            string cause = null == link ? "" : link.CurrentCause;
            return string.IsNullOrEmpty(cause) ? "" : " (" + cause + ")";
        }

        private object Direct(string slug, PluginEntry entry, TransportFunc inner, bool live,
            string corr, string fullurl, Dictionary<string, object> senddef)
        {
            if (live && null != entry && "R2" == entry.Rung)
            {
                throw NoProxyR2(slug, corr);
            }
            string placeholder = SecretBroker.PlaceholderFor(slug);
            (string sendurl, Dictionary<string, object> filled) = Filled(entry, fullurl, senddef);
            senddef = filled;
            bool placed = false;

            // Injection: at the last boundary, below every recording feature,
            // and never into mock transports (design 3.3). Copy-on-inject:
            // the object graph reachable from ctx/spec/ctrl keeps the
            // placeholder, ever (design 5.3). The name is the one
            // registration resolved (design 7.4).
            if (live && null != entry && "R1" == entry.Rung && Carries(placeholder, sendurl, senddef))
            {
                string value;
                try
                {
                    value = CredentialOf(entry);
                }
                catch (StationError err)
                {
                    EmitErr(slug, corr, err);
                    throw;
                }

                senddef = new Dictionary<string, object>(senddef);
                SecretBroker.Substituted sent = SecretBroker.Substitute(sendurl,
                    Descriptor.AsMap(senddef.GetValueOrDefault("headers")), placeholder, value);
                placed = sent.Url != sendurl;
                sendurl = sent.Url;
                senddef["headers"] = sent.Headers;
                if (senddef.GetValueOrDefault("url") is string defurl)
                {
                    string sentdef = SecretBroker.Substitute(defurl, null, placeholder, value).Url;
                    senddef["url"] = sentdef;
                    placed = placed || sentdef != defurl;
                }
            }

            long started = Now();

            object res;
            try
            {
                res = inner(sendurl, senddef);
            }
            catch (Exception err)
            {
                EmitHttp(slug, corr, fullurl, senddef, 0, started, 0);
                EmitErr(slug, corr, err);
                Exception clean = Scrubbed(err, placed);
                if (ReferenceEquals(clean, err))
                {
                    throw;
                }
                throw clean;
            }
            return Responded(slug, corr, fullurl, senddef, res, started);
        }

        // Without a Content-Length a body the SDK reads as it goes is counted
        // as it is read, and the event waits for its end, the operation's
        // next request or end, or Close().
        // Bytes are the declared length, else what the link read, else, for a
        // body the SDK's fetcher read whole, the text it decoded.
        private object Responded(string slug, string corr, string fullurl,
            Dictionary<string, object> senddef, object res, long started, long? read = null)
        {
            long at = Now();
            if (!(res is IDictionary<string, object> answer))
            {
                EmitHttp(slug, corr, fullurl, senddef, 0, started, 0, at);
                return res;
            }
            object given = answer.TryGetValue("status", out object sraw) ? sraw : null;
            int status = Descriptor.IsNumber(given)
                ? Convert.ToInt32(given, CultureInfo.InvariantCulture) : 0;
            object headers = answer.TryGetValue("headers", out object hraw) ? hraw : null;
            object declared = Descriptor.GetProp(headers, "content-length");
            object body = answer.TryGetValue("body", out object braw) ? braw : null;
            if (null != declared || !(body is Stream stream))
            {
                long bytes = null != declared ? DeclaredBytes(declared)
                    : null != read ? read.Value
                    : body is string text
                        ? ProxyLink.Encoded(text, Descriptor.GetProp(headers, "content-type") as string)
                        : 0;
                EmitHttp(slug, corr, fullurl, senddef, status, started, bytes, at);
                return res;
            }

            var counted = new CountedBody(this, stream, corr,
                bytes => EmitHttp(slug, corr, fullurl, senddef, status, started, bytes, at));
            lock (gate)
            {
                waiting.Add(counted);
                if (null != corr)
                {
                    if (!pendingOf.TryGetValue(corr, out List<CountedBody> pending))
                    {
                        pending = new List<CountedBody>();
                        pendingOf[corr] = pending;
                    }
                    pending.Add(counted);
                }
            }
            var out_ = new Dictionary<string, object>(answer);
            out_["body"] = counted;
            return out_;
        }

        private static long DeclaredBytes(object declared)
        {
            return long.TryParse(Convert.ToString(declared, CultureInfo.InvariantCulture).Trim(),
                NumberStyles.Integer, CultureInfo.InvariantCulture, out long bytes) ? bytes : 0;
        }

        // The envelope (design 8.2, station-attach.md §4). A gap the wire
        // cannot carry goes direct with a warning, or refuses where that
        // would leak.
        private object ViaProxy(string slug, PluginEntry entry, TransportFunc inner, bool streams,
            string corr, string fullurl, Dictionary<string, object> senddef)
        {
            string rung = null == entry ? "none" : entry.Rung;
            bool r2 = "R2" == rung;
            (fullurl, senddef) = Filled(entry, fullurl, senddef);

            ProxySession session = link.Session(slug, Attach.AttachWait);
            if (null == session)
            {
                return Sideways(slug, entry, inner, corr, fullurl, senddef,
                    "instance \"" + slug + "\" is not registered with the proxy" + CauseOf());
            }

            string value = "";
            if ("R1" == rung && Carries(SecretBroker.PlaceholderFor(slug), fullurl, senddef))
            {
                try
                {
                    value = CredentialOf(entry);
                }
                catch (StationError err)
                {
                    EmitErr(slug, corr, err);
                    throw;
                }
            }
            object body = senddef.GetValueOrDefault("body");
            CancellationToken signal = senddef.GetValueOrDefault("signal") is CancellationToken given
                ? given : CancellationToken.None;
            long started = Now();

            // A grant comes only with a registration, so an approval given
            // since the last one shows up only on the next.
            if (r2 && null == session.Binding.Grant)
            {
                session = Renewed(slug, session);
            }

            for (int attempt = 0; ; attempt++)
            {
                if (r2 && link.Ageing(session))
                {
                    session = Renewed(slug, session);
                }

                // What a forward can carry is the binding's to say, and a
                // renewal may change it.
                object carries = session.Binding.Carries;
                Attach.Placement put = Attach.Placed(rung, fullurl,
                    Descriptor.AsMap(senddef.GetValueOrDefault("headers")),
                    SecretBroker.PlaceholderFor(slug), value, carries);
                if (null != put.Gap)
                {
                    return Sideways(slug, entry, inner, corr, fullurl, senddef, "the credential of \""
                        + slug + "\" goes in the URL, where the proxy "
                        + (r2 ? "cannot place it" : "would capture it") + " (station-attach.md §7)");
                }
                // The SDK's fetcher sends text as StringContent, typed so.
                Dictionary<string, object> headers = put.Headers;
                if (body is string text && 0 < text.Length && !Typed(headers))
                {
                    headers = new Dictionary<string, object>(headers)
                    {
                        ["content-type"] = "application/json; charset=utf-8",
                    };
                }
                Dictionary<string, object> env = Attach.EnvelopeOf(fullurl,
                    Text(senddef.GetValueOrDefault("method")), headers, body, carries);
                if (null == env)
                {
                    return Sideways(slug, entry, inner, corr, fullurl, senddef, "the request body of \""
                        + slug + "\" is " + (Attach.Carried(carries, "body") ? "neither text nor bytes"
                            : "not text") + ", which the proxy cannot carry (station-attach.md §7)");
                }
                bool secret = 0 != put.Redact.Count || null != put.Credential;

                if (r2 && null == session.Binding.Grant)
                {
                    var nogrant = new StationError("station_no_proxy", "the proxy holds no grant for \""
                        + slug + "\": it reports state \"" + session.Binding.State + "\" and resolve \""
                        + session.Binding.Resolve + "\"" + ("pending" == session.Binding.State
                            ? "; approve it with `voxgig-station approve " + slug + "`" : ""));
                    EmitErr(slug, corr, nogrant);
                    throw nogrant;
                }

                ProxyLink.Forwarded out_ = link.Forward(session, corr, env,
                    r2 ? session.Binding.Grant : null, put.Redact, put.Credential, signal, streams);

                if ("response" == out_.Kind)
                {
                    return Responded(slug, corr, fullurl, senddef, out_.Response, started, out_.Read);
                }
                // Cancelled as a direct send would be, and the link stays as it is.
                if ("aborted" == out_.Kind)
                {
                    var aborted = new Exception("fetch: request aborted",
                        new OperationCanceledException("request aborted"));
                    EmitHttp(slug, corr, fullurl, senddef, 0, started, 0);
                    EmitErr(slug, corr, aborted);
                    throw aborted;
                }
                // The upstream answered, and its body was cut short, as a
                // direct read may be.
                if ("failed" == out_.Kind)
                {
                    var failed = new Exception("fetch: " + out_.Err.Message, out_.Err);
                    EmitHttp(slug, corr, fullurl, senddef, 0, started, 0);
                    EmitErr(slug, corr, failed);
                    throw Scrubbed(failed, secret);
                }

                Attach.Decision then = Attach.After(proxyMode, rung, attempt, out_.Outcome());
                if ("renew" == then.Then)
                {
                    ProxySession fresh = link.Renew(slug);
                    if (null != fresh)
                    {
                        session = fresh;
                        continue;
                    }
                    then = Attach.After(proxyMode, rung, attempt + 1, out_.Outcome());
                }
                if (then.Detach)
                {
                    link.Lose("lost" == out_.Kind ? "lost: " + out_.Message : "refused: " + out_.Refused);
                }
                if ("direct" == then.Then)
                {
                    return Direct(slug, entry, inner, true, corr, fullurl, senddef);
                }

                if ("lost" == out_.Kind)
                {
                    EmitHttp(slug, corr, fullurl, senddef, 0, started, 0);
                    if (null != then.Raise)
                    {
                        var gone = new StationError("station_no_proxy",
                            "the proxy was lost during the operation (" + out_.Message + ")");
                        EmitErr(slug, corr, gone);
                        throw gone;
                    }
                    var lost = new Exception("proxy lost during the operation: " + out_.Message);
                    EmitErr(slug, corr, lost);
                    throw Scrubbed(lost, secret);
                }

                string message = Redact(out_.Message);
                if (null == then.Raise)
                {
                    EmitHttp(slug, corr, fullurl, senddef, 0, started, 0);
                    var plain = new Exception(message);
                    EmitErr(slug, corr, plain);
                    throw plain;
                }
                var refusal = new StationError(then.Raise, then.Detach
                    ? "the proxy refused the operation (" + out_.Refused + ": " + message + ")"
                    : then.Raise == out_.Refused
                        ? message
                        : "the proxy refused a request this library built: " + message);
                EmitErr(slug, corr, refusal);
                throw refusal;
            }
        }

        private static bool Typed(Dictionary<string, object> headers)
        {
            foreach (KeyValuePair<string, object> header in headers)
            {
                if (null != header.Value
                    && "content-type".Equals(header.Key, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }

        private object Sideways(string slug, PluginEntry entry, TransportFunc inner, string corr,
            string fullurl, Dictionary<string, object> senddef, string why)
        {
            if (null != Attach.Aside(proxyMode, null == entry ? "none" : entry.Rung).Raise)
            {
                var err = new StationError("station_no_proxy", why);
                EmitErr(slug, corr, err);
                throw err;
            }
            WarnOnce(slug, why + "; it goes directly instead");
            return Direct(slug, entry, inner, true, corr, fullurl, senddef);
        }

        private ProxySession Renewed(string slug, ProxySession session)
        {
            return link.Renew(slug) ?? session;
        }

        private void WarnOnce(string slug, string message)
        {
            if (warned.TryAdd(slug + "\u0000" + message, true))
            {
                Warn(slug, message);
            }
        }

        // The events of responses an operation has not read to the end.
        private void Settle(string corr)
        {
            if (null == corr)
            {
                return;
            }
            List<CountedBody> pending;
            lock (gate)
            {
                pendingOf.Remove(corr, out pending);
            }
            if (null != pending)
            {
                foreach (CountedBody body in pending)
                {
                    body.Finish();
                }
            }
        }

        // The body as the SDK reads it, counted; its event goes at the end, an
        // error, disposal, or whichever settles it first. Nothing is read ahead.
        private sealed class CountedBody : Stream
        {
            private readonly Station station;
            private readonly Stream inner;
            private readonly string corr;
            private readonly Action<long> send;
            private readonly object counting = new object();
            private long bytes;
            private bool done;

            internal CountedBody(Station station, Stream inner, string corr, Action<long> send)
            {
                this.station = station;
                this.inner = inner;
                this.corr = corr;
                this.send = send;
            }

            public override bool CanRead => inner.CanRead;

            public override bool CanSeek => false;

            public override bool CanWrite => false;

            public override long Length => throw new NotSupportedException();

            public override long Position
            {
                get => throw new NotSupportedException();
                set => throw new NotSupportedException();
            }

            public override int Read(byte[] buffer, int offset, int count)
            {
                int got;
                try
                {
                    got = inner.Read(buffer, offset, count);
                }
                catch (Exception)
                {
                    Finish();
                    throw;
                }
                return Counted(got, count);
            }

            // The base class would run Read, deaf to the caller's token.
            public override async Task<int> ReadAsync(byte[] buffer, int offset, int count,
                CancellationToken token)
            {
                int got;
                try
                {
                    got = await inner.ReadAsync(buffer, offset, count, token).ConfigureAwait(false);
                }
                catch (Exception)
                {
                    Finish();
                    throw;
                }
                return Counted(got, count);
            }

            public override async ValueTask<int> ReadAsync(Memory<byte> buffer,
                CancellationToken token = default)
            {
                int got;
                try
                {
                    got = await inner.ReadAsync(buffer, token).ConfigureAwait(false);
                }
                catch (Exception)
                {
                    Finish();
                    throw;
                }
                return Counted(got, buffer.Length);
            }

            // A read of nothing ends nothing.
            private int Counted(int got, int count)
            {
                if (0 == got && 0 < count)
                {
                    Finish();
                }
                else
                {
                    lock (counting)
                    {
                        bytes += got;
                    }
                }
                return got;
            }

            public override void Flush()
            {
            }

            public override long Seek(long offset, SeekOrigin origin)
            {
                throw new NotSupportedException();
            }

            public override void SetLength(long value)
            {
                throw new NotSupportedException();
            }

            public override void Write(byte[] buffer, int offset, int count)
            {
                throw new NotSupportedException();
            }

            protected override void Dispose(bool disposing)
            {
                if (disposing)
                {
                    Finish();
                    inner.Dispose();
                }
                base.Dispose(disposing);
            }

            internal void Finish()
            {
                long total;
                lock (counting)
                {
                    if (done)
                    {
                        return;
                    }
                    done = true;
                    total = bytes;
                }
                lock (station.gate)
                {
                    station.waiting.Remove(this);
                    if (null != corr && station.pendingOf.TryGetValue(corr, out List<CountedBody> pending)
                        && pending.Remove(this) && 0 == pending.Count)
                    {
                        station.pendingOf.Remove(corr);
                    }
                }
                send(total);
            }
        }

        // A transport error may quote its URL, which carries a query-placed
        // value, and so may any inner exception behind it. Exception.Message
        // is read-only, so an equivalent stands in, keeping the inner
        // exception only when its whole chain reads clean.
        private Exception Scrubbed(Exception err, bool placed)
        {
            if (!placed)
            {
                return err;
            }
            string message = err.Message ?? "";
            string clean = Redact(message);
            bool chain = ReadsClean(err.InnerException);
            if (clean == message && chain)
            {
                return err;
            }
            return new Exception(clean, chain ? err.InnerException : null);
        }

        private bool ReadsClean(Exception link)
        {
            for (; null != link; link = link.InnerException)
            {
                string text = link.Message ?? "";
                if (Redact(text) != text)
                {
                    return false;
                }
            }
            return true;
        }

        /// <summary>Op events from the hook bridge (design 3 item 3).</summary>
        public void OpEvent(string slug, string corr, long? start,
            string entity, string opname, string outcome)
        {
            // PrePoint opens the operation; its first terminal stage alone emits.
            Settle(corr);
            if (null == corr || !openOps.TryRemove(corr, out bool _))
            {
                return;
            }
            var ev = Event("op", slug, corr);
            ev["op"] = new Dictionary<string, object>
            {
                ["entity"] = entity ?? "",
                ["op"] = opname ?? "",
                ["outcome"] = outcome,
                ["durationMs"] = null == start ? 0L : Now() - start.Value,
            };
            Emit(ev);
        }

        private static readonly Regex Authority =
            new Regex("^[a-zA-Z][a-zA-Z0-9+.-]*://[^/?#]*", RegexOptions.CultureInvariant);

        // The hosts policy's key, as URL.hostname reads it: the host after
        // the userinfo's last `@` (System.Uri refuses a raw one), lower-cased,
        // an IPv6 host with its brackets, and no port.
        internal static string PolicyHostname(string url)
        {
            Match head = Authority.Match(url ?? "");
            if (!head.Success)
            {
                return "";
            }
            string authority = head.Value.Substring(head.Value.IndexOf("://", StringComparison.Ordinal) + 3);
            string host = authority.Substring(authority.LastIndexOf('@') + 1).ToLowerInvariant();
            if (host.StartsWith("[", StringComparison.Ordinal))
            {
                int end = host.IndexOf(']');
                return -1 == end ? "" : host.Substring(0, end + 1);
            }
            int colon = host.IndexOf(':');
            return -1 == colon ? host : host.Substring(0, colon);
        }

        // A URL reported whole loses its userinfo first: a value the broker
        // never held, so no scrub can find it in the event.
        internal static string WithoutUserinfo(string text)
        {
            Match head = Authority.Match(text ?? "");
            int at = head.Success ? head.Value.LastIndexOf('@') : -1;
            if (-1 == at)
            {
                return text;
            }
            return text.Substring(0, text.IndexOf("://", StringComparison.Ordinal) + 3)
                + text.Substring(at + 1);
        }

        private void EmitHttp(string slug, string corr, string fullurl,
            Dictionary<string, object> fetchdef, int status, long started, long bytes)
        {
            EmitHttp(slug, corr, fullurl, fetchdef, status, started, bytes, Now());
        }

        // `at` is when the response arrived, which a body read later must not move.
        private void EmitHttp(string slug, string corr, string fullurl,
            Dictionary<string, object> fetchdef, int status, long started, long bytes, long at)
        {
            string host = "";
            string path = WithoutUserinfo(fullurl);
            // A scheme-less path parses as an implicit file URI on Unix; it is
            // reported whole, like an unparseable URL.
            if (Uri.TryCreate(fullurl, UriKind.Absolute, out Uri uri) && !uri.IsFile)
            {
                host = uri.IsDefaultPort
                    ? (uri.Host ?? "")
                    : uri.Host + ":" + uri.Port.ToString(CultureInfo.InvariantCulture);
                path = uri.AbsolutePath ?? "";
            }

            object method = null == fetchdef ? null : fetchdef.GetValueOrDefault("method");

            var ev = Event("http", slug, corr);
            ev["t"] = started;
            ev["http"] = new Dictionary<string, object>
            {
                ["method"] = method is string mtext && 0 != mtext.Length ? mtext : "GET",
                ["host"] = host,
                ["path"] = path,
                ["status"] = status,
                ["durationMs"] = at - started,
                ["bytes"] = bytes,
            };
            Emit(ev);
        }

        private void EmitErr(string slug, string corr, Exception err)
        {
            var errmap = new Dictionary<string, object>();
            if (err is StationError serr)
            {
                errmap["code"] = serr.Code;
            }
            // The scrub keeps an upstream echo of a credential out of the
            // event stream (design 7 as revised: exact-value, no length
            // floor).
            errmap["message"] = Redact(err.Message ?? err.ToString());

            var ev = Event("error", slug, corr);
            ev["err"] = errmap;
            Emit(ev);
        }

        // --- the query/observe surface (design 3.2, 6) ---

        /// <summary>One row per live instance, an auto-tagged client among them.</summary>
        public List<Dictionary<string, object>> Plugins()
        {
            lock (gate)
            {
                var out_ = new List<Dictionary<string, object>>();
                foreach (PluginEntry entry in registry.Values)
                {
                    object api = entry.Descriptor["slug"];
                    var row = new Dictionary<string, object>
                    {
                        ["name"] = entry.Slug,
                        ["api"] = api,
                        ["slug"] = api,
                        ["descriptor"] = entry.Descriptor,
                        ["rung"] = entry.Rung,
                        ["warnings"] = new List<string>(entry.Warnings),
                    };
                    if (null != entry.Secretname)
                    {
                        row["secretname"] = entry.Secretname;
                    }
                    out_.Add(row);
                }
                return out_;
            }
        }

        public Dictionary<string, object> DescriptorOf(string slug)
        {
            lock (gate)
            {
                PluginEntry entry = registry.GetValueOrDefault(slug);
                if (null == entry)
                {
                    throw new StationError("station_no_plugin", "unknown plugin \"" + slug
                        + "\"; known: [" + string.Join(", ", registry.Keys) + "]");
                }
                return entry.Descriptor;
            }
        }

        public string CanonicalDescriptor(string slug)
        {
            return Descriptor.CanonicalSerialize(DescriptorOf(slug));
        }

        public List<Dictionary<string, object>> Events()
        {
            return buffer.Events();
        }

        public Action Tap(Action<Dictionary<string, object>> tap)
        {
            return buffer.Tap(tap);
        }

        public Dictionary<string, object> Status()
        {
            lock (gate)
            {
                var plugins = new List<Dictionary<string, object>>();
                foreach (PluginEntry entry in registry.Values)
                {
                    object api = entry.Descriptor["slug"];
                    plugins.Add(new Dictionary<string, object>
                    {
                        ["name"] = entry.Slug,
                        ["api"] = api,
                        ["slug"] = api,
                        ["rung"] = entry.Rung,
                    });
                }

                var out_ = new Dictionary<string, object>
                {
                    ["mode"] = null != link && link.IsAttached ? "attached" : "solo",
                    ["profile"] = profile["name"],
                    ["plugins"] = plugins,
                    ["events"] = buffer.Status(),
                };
                if (null != link)
                {
                    out_["proxy"] = link.Status();
                }
                return out_;
            }
        }

        public string Redact(string text)
        {
            return broker.Scrub(text);
        }

        public void RefreshSecrets()
        {
            broker.Refresh();
        }

        /// <summary>
        /// Close(): the events of bodies still being read, a warning for each
        /// thing no instance used, then the proxy's queue flushed and its
        /// sessions ended. The link is closed outside this station's lock,
        /// since its last flush waits on calls that emit through it.
        /// </summary>
        public void Close()
        {
            List<string> warnings;
            List<CountedBody> unread;
            lock (gate)
            {
                if (closed)
                {
                    return;
                }
                closed = true;
                warnings = Unused();
                unread = new List<CountedBody>(waiting);
            }
            foreach (CountedBody body in unread)
            {
                body.Finish();
            }
            foreach (string warning in warnings)
            {
                Warn(null, warning);
            }
            lock (AmbientGate)
            {
                if (ReferenceEquals(ambient, this))
                {
                    ambient = null;
                    ambientOpts = null;
                }
            }
            link?.Close();
        }

        // --- internals ---

        private static Dictionary<string, object> Event(string kind, string plugin, string corr)
        {
            var out_ = new Dictionary<string, object>
            {
                ["t"] = Now(),
                ["kind"] = kind,
            };
            if (null != plugin)
            {
                out_["plugin"] = plugin;
                out_["api"] = Profile.RefApi(plugin);
            }
            if (null != corr)
            {
                out_["corr"] = corr;
            }
            return out_;
        }

        // A declared instance nothing built, and an api block whose
        // free-form key no instance shares.
        private List<string> Unused()
        {
            var output = new List<string>();
            var apis = new HashSet<string>();
            var built = new HashSet<string>();
            foreach (string name in registry.Keys)
            {
                apis.Add(Profile.RefApi(name));
                built.Add(DeclaredRef(name));
            }
            var sdk = Descriptor.AsMap(profile["sdk"]);
            var refs = new List<string>(sdk.Keys);
            refs.Sort(StringComparer.Ordinal);
            foreach (string ref_ in refs)
            {
                apis.Add(Profile.RefApi(ref_));
                if (!built.Contains(ref_)
                    && !false.Equals(Descriptor.AsMap(sdk[ref_]).GetValueOrDefault("active")))
                {
                    output.Add("declared instance \"" + ref_ + "\" was never built");
                }
            }
            var slugs = new List<string>(Descriptor.AsMap(profile.GetValueOrDefault("api")).Keys);
            slugs.Sort(StringComparer.Ordinal);
            foreach (string slug in slugs)
            {
                if (!apis.Contains(slug))
                {
                    output.Add("api block \"" + slug + "\" is referenced by no instance");
                }
            }
            return output;
        }

        private void Warn(string plugin, string message)
        {
            var ev = Event("station", plugin, null);
            ev["meta"] = new Dictionary<string, object> { ["warn"] = message };
            Emit(ev);
        }

        private void Emit(Dictionary<string, object> ev)
        {
            buffer.Emit(ev);
        }

        private static long Now()
        {
            return DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        }

        private static string Text(object val)
        {
            return val is string text ? text : null;
        }

        private static string FirstNonEmpty(params string[] vals)
        {
            foreach (string val in vals)
            {
                if (!string.IsNullOrEmpty(val))
                {
                    return val;
                }
            }
            return null;
        }
    }
}

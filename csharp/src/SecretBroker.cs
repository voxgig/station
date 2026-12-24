// The secret broker (station design 5): sekreto resolves, station places.
// The broker holds resolved values privately - they never enter options,
// events, or captures; the SDK sees only the placeholder.
//
// A port of typescript/src/secrets.ts, which is canonical.

using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Net;
using System.Text;

using Voxgig.Sekreto;
using Voxgig.Sekreto.Plugins;

namespace Voxgig.Station
{
    public class SecretBroker
    {
        /// <summary>A substituted URL plus its header copy.</summary>
        public sealed class Substituted
        {
            public readonly string Url;
            public readonly Dictionary<string, object> Headers;

            internal Substituted(string url, Dictionary<string, object> headers)
            {
                Url = url;
                Headers = headers;
            }
        }

        /// <summary>
        /// What Fill() hands the wire: the URL, the fetchdef's own url, and
        /// a copy of the headers.
        /// </summary>
        public sealed class Filled
        {
            public readonly string Url;
            public readonly string Defurl;
            public readonly Dictionary<string, object> Headers;

            internal Filled(string url, string defurl, Dictionary<string, object> headers)
            {
                Url = url;
                Defurl = defurl;
                Headers = headers;
            }
        }

        private readonly Sekreto.Sekreto sekreto;

        // Resident credentials construction took out, by instance and
        // position (design 3.6).
        private readonly Dictionary<string, Dictionary<int, string>> overrides =
            new Dictionary<string, Dictionary<int, string>>();
        private readonly Dictionary<string, string> cache =
            new Dictionary<string, string>();

        // Every value this broker ever held, for the exact-value scrub.
        private readonly List<string> held = new List<string>();

        private readonly object gate = new object();

        public static string PlaceholderFor(string slug)
        {
            return "[station:" + slug + "]";
        }

        /// <summary>A Basic credential's one value: the Base64 of the first, a colon and the second.</summary>
        public static string BasicComposite(string first, string second)
        {
            return Convert.ToBase64String(Encoding.UTF8.GetBytes(first + ":" + second));
        }

        /// <summary>
        /// Every UTF-8 byte outside RFC 3986's unreserved set becomes upper-case %XX.
        /// </summary>
        public static string EncodeQueryValue(string value)
        {
            var out_ = new StringBuilder();
            foreach (byte b in Encoding.UTF8.GetBytes(value ?? ""))
            {
                if (IsUnreserved(b))
                {
                    out_.Append((char)b);
                }
                else
                {
                    out_.Append('%').Append(b.ToString("X2", CultureInfo.InvariantCulture));
                }
            }
            return out_.ToString();
        }

        /// <summary>
        /// The placeholder becomes the value in header values and in the URL
        /// query, where an SDK percent-encodes it (any hex case) and the value
        /// is encoded in turn. The path and fragment are never touched; the
        /// headers are a copy.
        /// </summary>
        public static Substituted Substitute(string url, IDictionary<string, object> headers,
            string placeholder, string value)
        {
            var out_ = null == headers
                ? new Dictionary<string, object>()
                : new Dictionary<string, object>(headers);
            if (string.IsNullOrEmpty(placeholder))
            {
                return new Substituted(url, out_);
            }

            foreach (string name in new List<string>(out_.Keys))
            {
                if (out_[name] is string text && text.Contains(placeholder))
                {
                    out_[name] = text.Replace(placeholder, value);
                }
            }

            int q = url.IndexOf('?');
            int hash = url.IndexOf('#');
            if (0 > q || (0 <= hash && hash < q))
            {
                return new Substituted(url, out_);
            }
            int end = 0 > hash ? url.Length : hash;
            string encoded = EncodeQueryValue(value);
            var query = new StringBuilder();
            for (int i = q + 1; i < end;)
            {
                int n = MatchAt(url, i, end, placeholder);
                if (0 < n)
                {
                    query.Append(encoded);
                    i += n;
                }
                else
                {
                    query.Append(url[i]);
                    i++;
                }
            }
            return new Substituted(
                url.Substring(0, q + 1) + query.ToString() + url.Substring(end), out_);
        }

        /// <summary>Whether the placeholder is where Substitute() would find it.</summary>
        public static bool Holds(string url, IDictionary<string, object> headers,
            string placeholder)
        {
            if (string.IsNullOrEmpty(placeholder))
            {
                return false;
            }
            if (null != headers)
            {
                foreach (object value in headers.Values)
                {
                    if (value is string text && text.Contains(placeholder))
                    {
                        return true;
                    }
                }
            }
            int q = url.IndexOf('?');
            int hash = url.IndexOf('#');
            if (0 > q || (0 <= hash && hash < q))
            {
                return false;
            }
            int end = 0 > hash ? url.Length : hash;
            for (int i = q + 1; i < end; i++)
            {
                if (0 < MatchAt(url, i, end, placeholder))
                {
                    return true;
                }
            }
            return false;
        }

        /// <summary>
        /// The placeholder where the SDK placed no credential, by the proxy's
        /// rules (`fillCredential`): a request that holds one keeps what it
        /// holds. The headers are a copy; `defurl` is null where the fetchdef
        /// has none.
        /// </summary>
        public static Filled Fill(Construct.Place place, string placeholder, string url,
            string defurl, IDictionary<string, object> headers)
        {
            var out_ = null == headers
                ? new Dictionary<string, object>()
                : new Dictionary<string, object>(headers);
            if (null == place || Holds(url, out_, placeholder)
                || (null != defurl && Holds(defurl, null, placeholder)))
            {
                return new Filled(url, defurl, out_);
            }

            if ("query" == place.In)
            {
                return new Filled(FillQuery(url, place.Name, placeholder),
                    null == defurl ? null : FillQuery(defurl, place.Name, placeholder), out_);
            }

            if ("cookie" == place.In)
            {
                string pair = place.Name + "=" + placeholder;
                string at = null;
                foreach (string name in out_.Keys)
                {
                    if ("cookie" == name.ToLowerInvariant())
                    {
                        at = name;
                        break;
                    }
                }
                if (null == at)
                {
                    out_["cookie"] = pair;
                    return new Filled(url, defurl, out_);
                }
                string jar = out_[at] as string ?? "";
                foreach (string cookie in jar.Split(';'))
                {
                    if (cookie.Trim().Split('=')[0] == place.Name)
                    {
                        return new Filled(url, defurl, out_);
                    }
                }
                out_[at] = 0 == jar.Length ? pair : jar + "; " + pair;
                return new Filled(url, defurl, out_);
            }

            string lower = place.Name.ToLowerInvariant();
            var same = new List<string>();
            foreach (KeyValuePair<string, object> header in out_)
            {
                if (lower == header.Key.ToLowerInvariant())
                {
                    if (header.Value is string text && 0 < text.Length)
                    {
                        return new Filled(url, defurl, out_);
                    }
                    same.Add(header.Key);
                }
            }
            foreach (string name in same)
            {
                out_.Remove(name);
            }
            out_[lower] = 0 == place.Prefix.Length ? placeholder : place.Prefix + " " + placeholder;
            return new Filled(url, defurl, out_);
        }

        // A URL holding a parameter of that name, as a form decoder reads it, keeps it.
        private static string FillQuery(string url, string name, string placeholder)
        {
            int hash = url.IndexOf('#');
            int end = 0 > hash ? url.Length : hash;
            int q = url.Substring(0, end).IndexOf('?');
            if (0 <= q)
            {
                foreach (string pair in url.Substring(q + 1, end - q - 1).Split('&'))
                {
                    int cut = pair.IndexOf('=');
                    if (name == FormDecode(0 > cut ? pair : pair.Substring(0, cut)))
                    {
                        return url;
                    }
                }
            }
            string sep = 0 > q ? "?" : q == end - 1 ? "" : "&";
            return url.Substring(0, end) + sep + EncodeQueryValue(name) + "="
                + EncodeQueryValue(placeholder) + url.Substring(end);
        }

        // A key with a malformed escape names no parameter, as Go's ParseQuery skips it.
        private static string FormDecode(string text)
        {
            for (int i = 0; i < text.Length; i++)
            {
                if ('%' == text[i] && (i + 2 >= text.Length
                    || 0 > HexValue(text[i + 1]) || 0 > HexValue(text[i + 2])))
                {
                    return null;
                }
            }
            byte[] bytes = WebUtility.UrlDecodeToBytes(Encoding.UTF8.GetBytes(text), 0,
                Encoding.UTF8.GetByteCount(text));
            return Encoding.UTF8.GetString(bytes);
        }

        // Every form of every value is matched against the original text and
        // the union of the matches redacted, so no replacement can hide
        // another form.
        private static string RedactValues(string text, List<string> values)
        {
            var forms = new List<string>();
            foreach (string value in values)
            {
                if (0 != value.Length)
                {
                    forms.Add(value);
                    forms.Add(EncodeQueryValue(value));
                }
            }
            var out_ = new StringBuilder();
            for (int i = 0; i < text.Length;)
            {
                int stop = Reach(text, i, forms);
                if (stop == i)
                {
                    out_.Append(text[i]);
                    i++;
                    continue;
                }
                for (int j = i + 1; j < stop; j++)
                {
                    int end = Reach(text, j, forms);
                    if (end > stop)
                    {
                        stop = end;
                    }
                }
                out_.Append("[redacted]");
                i = stop;
            }
            return out_.ToString();
        }

        private static int Reach(string text, int at, List<string> forms)
        {
            int end = at;
            foreach (string form in forms)
            {
                if (at + form.Length > end && at + form.Length <= text.Length
                    && 0 == string.CompareOrdinal(text, at, form, 0, form.Length))
                {
                    end = at + form.Length;
                }
            }
            return end;
        }

        private static int MatchAt(string text, int at, int end, string placeholder)
        {
            int i = at;
            foreach (char ch in placeholder)
            {
                if (i < end && text[i] == ch)
                {
                    i++;
                    continue;
                }
                if (i + 3 <= end && '%' == text[i])
                {
                    int hi = HexValue(text[i + 1]);
                    int lo = HexValue(text[i + 2]);
                    if (0 <= hi && 0 <= lo && hi * 16 + lo == ch)
                    {
                        i += 3;
                        continue;
                    }
                }
                return -1;
            }
            return i - at;
        }

        private static int HexValue(char c)
        {
            if ('0' <= c && c <= '9')
            {
                return c - '0';
            }
            if ('A' <= c && c <= 'F')
            {
                return c - 'A' + 10;
            }
            if ('a' <= c && c <= 'f')
            {
                return c - 'a' + 10;
            }
            return -1;
        }

        private static bool IsUnreserved(byte b)
        {
            return ('A' <= b && b <= 'Z') || ('a' <= b && b <= 'z') || ('0' <= b && b <= '9')
                || '-' == b || '.' == b || '_' == b || '~' == b;
        }

        /// <summary>
        /// Providers arrive in sekreto's own declarative ProviderSpec form, as
        /// the profile resolver gives them (design 5.2) - station neither
        /// extends nor validates it, so every provider sekreto gains is
        /// available the day it lands.
        /// </summary>
        public SecretBroker(object providerSpecs)
        {
            // One SekretoOptions, not MakeChain + ChainNames + the
            // three-argument constructor: sekreto folded the named-chain
            // pair into the constructor when its provider kinds moved onto
            // voxgig/plugin (sekreto 43eb579). The store name a chain entry
            // answers to is carried in the spec itself now, so the names no
            // longer travel beside the chain. Caching stays on - it is the
            // default, which is what the old `true` asked for.
            //
            // SekretoPlugins.All(), because a control surface does not get
            // to choose the chain: the profile does, at run time, and
            // station must honour any kind a station.json names. sekreto's
            // split put everything except dotenv/env/file/memory behind a
            // plugin definition the caller passes in, so without this a
            // profile naming `hashicorp` - or `minivault` - fails at Open()
            // with "unknown provider kind". Same call as the go port's
            // plugins.All(), for the same reason.
            List<object> specs = new List<object>();
            if (providerSpecs is IEnumerable given && !(providerSpecs is string))
            {
                foreach (object spec in given)
                {
                    specs.Add(spec);
                }
            }
            else if (null != providerSpecs)
            {
                specs.Add(providerSpecs);
            }

            sekreto = new Sekreto.Sekreto(new SekretoOptions
            {
                Plugins = SekretoPlugins.All(),
                Providers = specs,
            });
        }

        public void Hoist(string slug, string value, int index = 0)
        {
            lock (gate)
            {
                if (!overrides.TryGetValue(slug, out Dictionary<int, string> own))
                {
                    own = new Dictionary<int, string>();
                    overrides[slug] = own;
                }
                own[index] = value;
                Hold(value);
            }
        }

        /// <summary>Does a hoisted credential answer for this instance, at this position?</summary>
        public bool Hoisted(string slug, int index = 0)
        {
            lock (gate)
            {
                return overrides.TryGetValue(slug, out Dictionary<int, string> own)
                    && own.ContainsKey(index);
            }
        }

        /// <summary>A value the scrub keeps out of events and errors, never placed.</summary>
        public void Hold(string value)
        {
            lock (gate)
            {
                if (!string.IsNullOrEmpty(value) && !held.Contains(value))
                {
                    held.Add(value);
                }
            }
        }

        /// <summary>
        /// Resolve the value for a plugin's secret name. Misses and store
        /// errors keep sekreto's distinction (design 5.2): a miss is
        /// station_secret_no_value, a store that could not answer is
        /// station_secret_error with sekreto's message intact - and never a
        /// retry against a weaker store (sekreto owns the chain).
        /// </summary>
        public string Value(string slug, string name, int index = 0)
        {
            lock (gate)
            {
                if (overrides.TryGetValue(slug, out Dictionary<int, string> own)
                    && own.TryGetValue(index, out string over))
                {
                    return over;
                }

                if (cache.TryGetValue(name, out string cached))
                {
                    return cached;
                }

                string value;
                try
                {
                    value = sekreto.Get(name);
                }
                catch (SekretoError err)
                {
                    string message = err.Message ?? "";
                    if (message.Contains("unknown secret"))
                    {
                        throw new StationError("station_secret_no_value",
                            "no store had \"" + name + "\" for plugin \"" + slug + "\"");
                    }
                    throw new StationError("station_secret_error", message);
                }

                cache[name] = value;
                Hold(value);
                return value;
            }
        }

        /// <summary>
        /// Exact-value scrub, deliberately WITHOUT sekreto's four-character
        /// readability floor (design 7 as revised): on boundaries where the
        /// promise is absolute, every held value is scrubbed whatever its
        /// length. sekreto's own Redact() runs after, covering values resolved
        /// by the underlying instance that station never held; run first, its
        /// raw-value replacement could split an encoded form.
        /// </summary>
        public string Scrub(string text)
        {
            lock (gate)
            {
                return sekreto.Redact(RedactValues(text ?? "", held));
            }
        }

        /// <summary>
        /// Drop caches so the next resolve asks the stores again (rotation
        /// support rides on sekreto's Refresh, design 5.3).
        /// </summary>
        public void Refresh()
        {
            lock (gate)
            {
                cache.Clear();
                sekreto.Refresh();
            }
        }
    }
}

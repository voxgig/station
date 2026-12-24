// The library's half of the wire (docs/design/station-attach.md), a port of
// typescript/src/attach.ts, which is canonical. The decisions are pure, so
// the corpus's `degrade`, `envelope` and `redact` sections run them as they
// are; ProxyLink.cs holds the link itself.

using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Xml;

namespace Voxgig.Station
{
    public static class Attach
    {
        public const string Protocol = "1";
        public const string DefaultUrl = "http://127.0.0.1:8299";

        // Milliseconds, as the canonical's are.
        public const int ProbeTimeout = 1000;
        public const int AttachWait = 3000;
        public const int CallTimeout = 5000;
        // The proxy's own upstream timeout is 30s; a relayed body may run past this.
        public const int ForwardTimeout = 35000;
        public const int FlushDelay = 250;
        public const int QueueMax = 1000;
        public const int CloseWait = 1000;
        public const int BackoffMin = 1000;
        public const int BackoffMax = 30000;
        // The proxy holds a long-poll for 25s by default.
        public const int PollTimeout = 35000;

        private static readonly UTF8Encoding StrictUtf8 = new UTF8Encoding(false, true);

        /// <summary>Where the link starts, before any probe answers: off, probing, or solo with a cause.</summary>
        public sealed class Opening
        {
            public readonly string Link;
            public readonly string Url;
            public readonly string Cause;

            internal Opening(string link, string url, string cause)
            {
                Link = link;
                Url = url;
                Cause = cause;
            }
        }

        /// <summary>The probe's answer; a null Health is no answer at all.</summary>
        public sealed class Health
        {
            public readonly int Status;
            public readonly string Proof;
            public readonly string Body;

            public Health(int status, string proof, string body)
            {
                Status = status;
                Proof = proof;
                Body = body;
            }
        }

        /// <summary>Attached, or solo with a cause.</summary>
        public sealed class Verdict
        {
            public readonly string Link;
            public readonly string Cause;

            internal Verdict(string link, string cause)
            {
                Link = link;
                Cause = cause;
            }
        }

        /// <summary>What Route, Aside and After decide; only the set fields apply.</summary>
        public sealed class Decision
        {
            public readonly string Then;
            public readonly string Raise;
            public readonly bool Warn;
            public readonly bool Detach;

            internal Decision(string then, string raise, bool warn, bool detach)
            {
                Then = then;
                Raise = raise;
                Warn = warn;
                Detach = detach;
            }

            internal static Decision To(string then)
            {
                return new Decision(then, null, false, false);
            }

            internal static Decision Raising(string code)
            {
                return new Decision(null, code, false, false);
            }
        }

        /// <summary>A forward that did not answer: refused with a code, or lost.</summary>
        public sealed class Outcome
        {
            public readonly string Refused;
            public readonly bool Lost;
            public readonly bool Delivered;

            private Outcome(string refused, bool lost, bool delivered)
            {
                Refused = refused;
                Lost = lost;
                Delivered = delivered;
            }

            public static Outcome RefusedWith(string code)
            {
                return new Outcome(code, false, false);
            }

            public static Outcome LostWith(bool delivered)
            {
                return new Outcome(null, true, delivered);
            }
        }

        public sealed class ProbeCall
        {
            public readonly string Method;
            public readonly string Path;
            public readonly Dictionary<string, string> Headers;

            internal ProbeCall(string method, string path, Dictionary<string, string> headers)
            {
                Method = method;
                Path = path;
                Headers = headers;
            }
        }

        /// <summary>The proxy's answer to a forward, by kind: response, refused or lost.</summary>
        public sealed class Answer
        {
            public readonly string Kind;
            public readonly int Status;
            public readonly List<string[]> Headers;
            public readonly bool Empty;
            public readonly string Code;
            public readonly string Message;

            internal Answer(string kind, int status, List<string[]> headers, bool empty,
                string code, string message)
            {
                Kind = kind;
                Status = status;
                Headers = headers;
                Empty = empty;
                Code = code;
                Message = message;
            }
        }

        /// <summary>
        /// An attached operation's headers and what Station-Redact and
        /// Station-Credential carry, or a gap.
        /// </summary>
        public sealed class Placement
        {
            public readonly string Gap;
            public readonly Dictionary<string, object> Headers;
            public readonly List<string> Redact;
            public readonly string Credential;

            internal Placement(string gap, Dictionary<string, object> headers, List<string> redact,
                string credential)
            {
                Gap = gap;
                Headers = headers;
                Redact = redact;
                Credential = credential;
            }
        }

        public static string TokenPath()
        {
            return Path.Combine(Home(), ".voxgig", "station", "token");
        }

        // Verified, a HOME naming no folder reads as "", and a path under it as the working folder's.
        internal static string Home()
        {
            return Environment.GetFolderPath(Environment.SpecialFolder.UserProfile,
                Environment.SpecialFolderOption.DoNotVerify);
        }

        public static string Proof(string token, string nonce)
        {
            return Hex(HMACSHA256.HashData(Encoding.UTF8.GetBytes(token),
                Encoding.UTF8.GetBytes(nonce)));
        }

        /// <summary>
        /// The `app` a registration names: the assembly of the one project file in the
        /// nearest folder up from the application root, within its repository, that
        /// has any, else the entry assembly's name. A project file is read, never built.
        /// </summary>
        public static string AppName(string root, string main)
        {
            var folder = new DirectoryInfo(Path.GetFullPath(string.IsNullOrEmpty(root) ? "." : root));
            while (null != folder)
            {
                string[] projects = ProjectFiles(folder.FullName);
                if (1 == projects.Length)
                {
                    return AssemblyName(projects[0])
                        ?? Path.GetFileNameWithoutExtension(projects[0]);
                }
                if (1 < projects.Length
                    || Directory.Exists(Path.Combine(folder.FullName, ".git"))
                    || File.Exists(Path.Combine(folder.FullName, ".git")))
                {
                    break;
                }
                folder = folder.Parent;
            }
            return main ?? "";
        }

        /// <summary>What the process was asked to run: its entry assembly's name.</summary>
        public static string MainName()
        {
            return Assembly.GetEntryAssembly()?.GetName().Name ?? "";
        }

        /// <summary>Design 8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback.</summary>
        public static string Discover(string proxy, string env)
        {
            if ("auto" != proxy && "require" != proxy)
            {
                return proxy;
            }
            return string.IsNullOrEmpty(env) ? DefaultUrl : env;
        }

        /// <summary>station-attach.md §1: where the link starts.</summary>
        public static Opening OpeningFor(string proxy, string env, bool token)
        {
            if ("off" == proxy)
            {
                return new Opening("off", null, null);
            }
            string url = Discover(proxy, env);
            if (null == HttpBase(url))
            {
                return new Opening("solo", url, "not found: \"" + url + "\" is not an http(s) URL");
            }
            return token ? new Opening("probing", url, null) : new Opening("solo", url, "not found");
        }

        /// <summary>station-attach.md §1: the probe carries a nonce for the proof, and no token.</summary>
        public static ProbeCall ProbeRequest(string token, string nonce)
        {
            string path = "/v1/health?nonce=" + nonce;
            return new ProbeCall("GET", path, WireHeaders(token, path, null));
        }

        /// <summary>station-attach.md §1: the link after the probe's answer, or after none.</summary>
        public static Verdict VerdictOf(string token, string nonce, Health health)
        {
            if (null == health)
            {
                return new Verdict("solo", "not found");
            }
            if (401 == health.Status || 403 == health.Status)
            {
                return new Verdict("solo", "auth failed");
            }
            string[] failure = WireError(health.Body);
            if (null != failure && "station_protocol" == failure[0])
            {
                return new Verdict("solo", "protocol " + Protocol + " not accepted");
            }
            if (!IsProof(health.Proof)
                || !CryptographicOperations.FixedTimeEquals(Encoding.UTF8.GetBytes(health.Proof),
                    Encoding.UTF8.GetBytes(Proof(token, nonce))))
            {
                return new Verdict("solo", "proof-of-token failed");
            }
            return new Verdict("attached", null);
        }

        /// <summary>station-attach.md §1 and §4: how one operation goes, by the link's state.</summary>
        public static Decision Route(string proxy, string link, string rung, bool live)
        {
            if ("attached" == link)
            {
                return Decision.To(live ? "forward" : "direct");
            }
            if ("require" != proxy && !(live && "R2" == rung))
            {
                return Decision.To("direct");
            }
            if ("probing" == link)
            {
                return Decision.To("wait");
            }
            return Decision.Raising("station_no_proxy");
        }

        /// <summary>station-attach.md §7: an operation the envelope cannot carry.</summary>
        public static Decision Aside(string proxy, string rung)
        {
            if (Strict(proxy, rung))
            {
                return Decision.Raising("station_no_proxy");
            }
            return new Decision("direct", null, true, false);
        }

        /// <summary>station-attach.md §5 and §6: what is left after a forward that did not answer.</summary>
        public static Decision After(string proxy, string rung, int attempt, Outcome outcome)
        {
            bool strictly = Strict(proxy, rung);
            if (outcome.Lost)
            {
                if (strictly)
                {
                    return new Decision(null, "station_no_proxy", false, true);
                }
                return new Decision(outcome.Delivered ? "transport" : "direct", null, false, true);
            }
            string code = outcome.Refused;
            if (0 == attempt && ("station_no_session" == code || "station_grant_expired" == code))
            {
                return Decision.To("renew");
            }
            if ("station_upstream" == code)
            {
                return Decision.To("transport");
            }
            if (StationError.IsKnownCode(code))
            {
                return Decision.Raising(code);
            }
            if ("station_forward_invalid" == code || "station_register_invalid" == code)
            {
                return Decision.Raising("station_protocol");
            }
            if (strictly)
            {
                return new Decision(null, "station_no_proxy", false, true);
            }
            return new Decision("direct", null, false, true);
        }

        /// <summary>station-attach.md §6: under auto, a link that never attached is not probed again.</summary>
        public static bool Reprobes(string proxy, bool ever)
        {
            return ever || "require" == proxy;
        }

        /// <summary>The reprobe backoff of station-attach.md §6.</summary>
        public static int NextBackoff(int wait)
        {
            return Math.Min(wait * 2, BackoffMax);
        }

        /// <summary>
        /// station-attach.md §4 and §7: an attached operation's headers, and
        /// what Station-Redact and Station-Credential carry.
        /// </summary>
        public static Placement Placed(string rung, string fullurl, IDictionary<string, object> headers,
            string placeholder, string value, object carries)
        {
            bool urls = Carried(carries, "url");
            if ("R1" == rung)
            {
                SecretBroker.Substituted sent =
                    SecretBroker.Substitute(fullurl, headers, placeholder, value);
                bool query = sent.Url != fullurl;
                if (query && !urls)
                {
                    return new Placement("url", null, null, null);
                }
                var changed = new List<string>();
                if (null != headers)
                {
                    foreach (KeyValuePair<string, object> header in headers)
                    {
                        if (header.Value is string text
                            && !(sent.Headers.TryGetValue(header.Key, out object now)
                                && now is string after && text == after))
                        {
                            changed.Add(header.Key);
                        }
                    }
                }
                return new Placement(null, sent.Headers, RedactNames(changed), query ? value : null);
            }
            if ("R2" == rung && !urls
                && SecretBroker.Substitute(fullurl, null, placeholder, "\u0000").Url != fullurl)
            {
                return new Placement("url", null, null, null);
            }
            var copied = null == headers
                ? new Dictionary<string, object>()
                : new Dictionary<string, object>(headers);
            return new Placement(null, copied, new List<string>(), null);
        }

        /// <summary>
        /// station-attach.md §4: protocol 1's envelope, or null for a body it
        /// cannot carry. The body is a string, or {base64}.
        /// </summary>
        public static Dictionary<string, object> EnvelopeOf(string fullurl, string method,
            IDictionary<string, object> headers, object body, object carries)
        {
            object sent = EnvelopeBody(body, Carried(carries, "body"));
            if (null == sent)
            {
                return null;
            }
            return new Dictionary<string, object>
            {
                ["url"] = fullurl,
                ["method"] = string.IsNullOrEmpty(method) ? "GET" : method.ToUpperInvariant(),
                ["headers"] = EnvelopeHeaders(headers),
                ["body"] = sent,
            };
        }

        /// <summary>station-attach.md §2: does the binding say the proxy carries this?</summary>
        public static bool Carried(object carries, string what)
        {
            return carries is IList list && list.Contains(what);
        }

        /// <summary>
        /// station-attach.md §4: the headers one POST /v1/forward adds. A null
        /// grant or credential is none.
        /// </summary>
        public static Dictionary<string, string> ForwardHeaders(string session, string instance,
            string corr, string grant, IList<string> redact, string credential)
        {
            var headers = new Dictionary<string, string>
            {
                ["station-session"] = session,
                ["station-plugin"] = instance,
                ["content-type"] = "application/json",
            };
            if (!string.IsNullOrEmpty(corr))
            {
                headers["station-corr"] = corr;
            }
            if (null != grant)
            {
                headers["station-grant"] = grant;
            }
            List<string> names = RedactNames(redact ?? new List<string>());
            if (0 < names.Count)
            {
                headers["station-redact"] = string.Join(", ", names);
            }
            if (null != credential)
            {
                headers["station-credential"] = SecretBroker.EncodeQueryValue(credential);
            }
            return headers;
        }

        /// <summary>§8.1: every call names the protocol, and every call but the probe carries the token.</summary>
        public static Dictionary<string, string> WireHeaders(string token, string path,
            IDictionary<string, string> headers)
        {
            var all = null == headers
                ? new Dictionary<string, string>()
                : new Dictionary<string, string>(headers);
            all["station-protocol"] = Protocol;
            if (!path.StartsWith("/v1/health", StringComparison.Ordinal))
            {
                all["authorization"] = "Bearer " + token;
            }
            return all;
        }

        /// <summary>
        /// station-attach.md §4 and §5: the proxy's answer to a forward, from
        /// its raw header pairs, flattened.
        /// </summary>
        public static Answer AnswerOf(IList<string> raw, byte[] body)
        {
            string text = RawHeader(raw, "station-status");
            if (null == text)
            {
                string[] failure = null == body ? null : WireError(Encoding.UTF8.GetString(body));
                if (null != failure)
                {
                    return new Answer("refused", 0, null, false, failure[0], failure[1]);
                }
                return new Answer("lost", 0, null, false, null, null);
            }
            int status = StatusNumber(text);
            if (!(200 <= status && status <= 599))
            {
                return new Answer("refused", 0, null, false, "station_upstream",
                    "upstream status " + text + " cannot be carried");
            }
            var headers = new List<string[]>();
            for (int i = 0; i + 1 < raw.Count; i += 2)
            {
                string name = raw[i].ToLowerInvariant();
                if (name.StartsWith("station-up-", StringComparison.Ordinal))
                {
                    headers.Add(new[] { name.Substring("station-up-".Length), raw[i + 1] });
                }
            }
            return new Answer("response", status, headers,
                204 == status || 205 == status || 304 == status, null, null);
        }

        /// <summary>The token the daemon wrote, or null for none.</summary>
        public static string ReadToken()
        {
            try
            {
                string token = Utf8(File.ReadAllBytes(TokenPath()));
                if (null == token)
                {
                    return null;
                }
                token = JsTrim(token);
                return 0 == token.Length ? null : token;
            }
            catch (Exception)
            {
                return null;
            }
        }

        // JavaScript's trim keeps U+0085, strips U+FEFF, the reverse of .NET's.
        internal static string JsTrim(string text)
        {
            int start = 0;
            int end = text.Length;
            while (start < end && JsBlank(text[start]))
            {
                start++;
            }
            while (end > start && JsBlank(text[end - 1]))
            {
                end--;
            }
            return text.Substring(start, end - start);
        }

        private static bool JsBlank(char unit)
        {
            return ('\t' <= unit && unit <= '\r') || ' ' == unit || '\u00a0' == unit || '\u1680' == unit
                || ('\u2000' <= unit && unit <= '\u200a') || '\u2028' == unit || '\u2029' == unit
                || '\u202f' == unit || '\u205f' == unit || '\u3000' == unit || '\ufeff' == unit;
        }

        /// <summary>The value as JSON in insertion order, numbers and strings as JSON.stringify writes them.</summary>
        public static string JsonText(object value)
        {
            var out_ = new StringBuilder();
            WriteJson(value, out_);
            return out_.ToString();
        }

        // An escaped pair, an escaped surrogate with no partner, or another escape.
        private static readonly Regex Escaped = new Regex(
            @"\\(?:u[dD][89abAB][0-9a-fA-F]{2}\\u[dD][c-fC-F][0-9a-fA-F]{2}|(?<lone>u[dD][89a-fA-F][0-9a-fA-F]{2})|.)");

        /// <summary>
        /// The JSON text as plain values, or null for text that is not strictly
        /// JSON. System.Text.Json reads no surrogate that has no partner.
        /// </summary>
        internal static object ParseJson(string text)
        {
            try
            {
                text = Escaped.Replace(text, found => found.Groups["lone"].Success ? @"\ufffd" : found.Value);
                using (JsonDocument doc = JsonDocument.Parse(text))
                {
                    return Plain(doc.RootElement);
                }
            }
            catch (Exception)
            {
                return null;
            }
        }

        // R2 and `require` never send around the proxy.
        internal static bool Strict(string proxy, string rung)
        {
            return "require" == proxy || "R2" == rung;
        }

        /// <summary>
        /// Where every call to the proxy starts: scheme, authority and path, or
        /// null for a URL that is not http(s). .NET's Uri reads it, so the link
        /// sends to exactly what it accepted.
        /// </summary>
        internal static string HttpBase(string url)
        {
            if (null == url || !Uri.TryCreate(url, UriKind.Absolute, out Uri base_)
                || !("http" == base_.Scheme || "https" == base_.Scheme))
            {
                return null;
            }
            return base_.Scheme + "://" + base_.Authority + base_.AbsolutePath.TrimEnd('/');
        }

        // The proxy reads the names case-insensitively; one spelling and order keeps
        // ports alike.
        internal static List<string> RedactNames(IEnumerable<string> names)
        {
            var out_ = new SortedSet<string>(StringComparer.Ordinal);
            foreach (string name in names)
            {
                out_.Add(name.ToLowerInvariant());
            }
            return new List<string>(out_);
        }

        // Text travels as a JSON string, and so do bytes that are UTF-8, byte order
        // mark included; other bytes only as base64, and a stream not at all.
        internal static object EnvelopeBody(object body, bool bytesCarried)
        {
            if (null == body)
            {
                return "";
            }
            if (body is string text)
            {
                return text;
            }
            if (body is byte[] bytes)
            {
                string decoded = Utf8(bytes);
                if (null != decoded)
                {
                    return decoded;
                }
                if (bytesCarried)
                {
                    return new Dictionary<string, object> { ["base64"] = Convert.ToBase64String(bytes) };
                }
            }
            return null;
        }

        // The proxy's client negotiates compression itself and hands back plain bytes.
        internal static Dictionary<string, object> EnvelopeHeaders(IDictionary<string, object> headers)
        {
            var out_ = new Dictionary<string, object>();
            if (null == headers)
            {
                return out_;
            }
            foreach (KeyValuePair<string, object> header in headers)
            {
                if (null == header.Value
                    || "accept-encoding" == header.Key.ToLowerInvariant())
                {
                    continue;
                }
                if (header.Value is IList items && !(header.Value is string))
                {
                    var texts = new List<object>();
                    foreach (object item in items)
                    {
                        texts.Add(StringText(item));
                    }
                    out_[header.Key] = texts;
                }
                else
                {
                    out_[header.Key] = StringText(header.Value);
                }
            }
            return out_;
        }

        // What String(value) gives in JavaScript, for a value JSON can hold.
        internal static string StringText(object raw)
        {
            if (null == raw)
            {
                return "null";
            }
            if (raw is bool flag)
            {
                return flag ? "true" : "false";
            }
            if (Descriptor.IsNumber(raw))
            {
                return NumberText(raw);
            }
            if (raw is IDictionary)
            {
                return "[object Object]";
            }
            return raw is IList list
                ? string.Join(",", list.Cast<object>().Select(one => null == one ? "" : StringText(one)))
                : Convert.ToString(raw, CultureInfo.InvariantCulture);
        }

        // The Number::toString of the canonical's language, of the double
        // nearest the number.
        internal static string NumberText(object raw)
        {
            double value = Convert.ToDouble(raw, CultureInfo.InvariantCulture);
            if (double.IsNaN(value))
            {
                return "NaN";
            }
            if (double.IsInfinity(value))
            {
                return 0 < value ? "Infinity" : "-Infinity";
            }
            if (0 == value)
            {
                return "0";
            }

            // The shortest digits that read back as the value, and where the
            // decimal point falls among them: value = 0.digits x 10^point.
            string shortest = Math.Abs(value).ToString("R", CultureInfo.InvariantCulture);
            int e = shortest.IndexOfAny(new[] { 'E', 'e' });
            string mantissa = 0 > e ? shortest : shortest.Substring(0, e);
            int exponent = 0 > e ? 0 : int.Parse(shortest.Substring(e + 1), NumberStyles.AllowLeadingSign,
                CultureInfo.InvariantCulture);
            int dot = mantissa.IndexOf('.');
            string digits = 0 > dot ? mantissa : mantissa.Remove(dot, 1);
            int point = (0 > dot ? mantissa.Length : dot) + exponent;
            int lead = 0;
            while (lead < digits.Length - 1 && '0' == digits[lead])
            {
                lead++;
            }
            digits = digits.Substring(lead).TrimEnd('0');
            point -= lead;
            int k = digits.Length;

            var out_ = new StringBuilder(0 > value ? "-" : "");
            if (k <= point && point <= 21)
            {
                out_.Append(digits).Append('0', point - k);
            }
            else if (0 < point && point <= 21)
            {
                out_.Append(digits, 0, point).Append('.').Append(digits, point, k - point);
            }
            else if (-6 < point && point <= 0)
            {
                out_.Append("0.").Append('0', -point).Append(digits);
            }
            else
            {
                int shown = point - 1;
                out_.Append(digits[0]);
                if (1 < k)
                {
                    out_.Append('.').Append(digits, 1, k - 1);
                }
                out_.Append('e').Append(0 <= shown ? '+' : '-')
                    .Append(Math.Abs(shown).ToString(CultureInfo.InvariantCulture));
            }
            return out_.ToString();
        }

        internal static string RawHeader(IList<string> raw, string name)
        {
            for (int i = 0; i + 1 < raw.Count; i += 2)
            {
                if (raw[i].ToLowerInvariant() == name)
                {
                    return raw[i + 1];
                }
            }
            return null;
        }

        // {code, message} of a proxy's refusal, or null for a body that is not one.
        internal static string[] WireError(string body)
        {
            object failure = Descriptor.GetProp(null == body ? null : ParseJson(body), "error");
            if (!(Descriptor.GetProp(failure, "code") is string code))
            {
                return null;
            }
            return new[] { code, Descriptor.GetProp(failure, "message") as string ?? "" };
        }

        internal static string Utf8(byte[] bytes)
        {
            try
            {
                return StrictUtf8.GetString(bytes);
            }
            catch (ArgumentException)
            {
                return null;
            }
        }

        internal static string Hex(byte[] bytes)
        {
            return Convert.ToHexString(bytes).ToLowerInvariant();
        }

        private static bool IsProof(string proof)
        {
            if (null == proof || 64 != proof.Length)
            {
                return false;
            }
            foreach (char c in proof)
            {
                if (!(('0' <= c && c <= '9') || ('a' <= c && c <= 'f')))
                {
                    return false;
                }
            }
            return true;
        }

        // A Station-Status of digits, read whole; a value past 999 cannot be
        // a response's status.
        private static int StatusNumber(string text)
        {
            if (!AllDigits(text))
            {
                return 0;
            }
            string significant = text.TrimStart('0');
            if (3 < significant.Length)
            {
                return 0;
            }
            return 0 == significant.Length
                ? 0
                : int.Parse(significant, NumberStyles.None, CultureInfo.InvariantCulture);
        }

        private static bool AllDigits(string text)
        {
            if (0 == text.Length)
            {
                return false;
            }
            foreach (char c in text)
            {
                if (!('0' <= c && c <= '9'))
                {
                    return false;
                }
            }
            return true;
        }

        private static string[] ProjectFiles(string folder)
        {
            try
            {
                return Directory.GetFiles(folder, "*.csproj");
            }
            catch (Exception)
            {
                return new string[0];
            }
        }

        // The last unconditional AssemblyName, as MSBuild's later-wins order
        // reads it; one built from properties is MSBuild's to evaluate, so
        // the file name stands.
        private static string AssemblyName(string project)
        {
            var settings = new XmlReaderSettings
            {
                DtdProcessing = DtdProcessing.Prohibit,
                XmlResolver = null,
            };
            try
            {
                var doc = new XmlDocument { XmlResolver = null };
                using (XmlReader reader = XmlReader.Create(project, settings))
                {
                    doc.Load(reader);
                }
                if ("Project" != doc.DocumentElement?.LocalName)
                {
                    return null;
                }
                string found = null;
                foreach (XmlNode group in doc.DocumentElement.ChildNodes)
                {
                    if (!(group is XmlElement props) || "PropertyGroup" != props.LocalName
                        || props.HasAttribute("Condition"))
                    {
                        continue;
                    }
                    foreach (XmlNode prop in props.ChildNodes)
                    {
                        if (prop is XmlElement named && "AssemblyName" == named.LocalName
                            && !named.HasAttribute("Condition"))
                        {
                            string name = named.InnerText.Trim();
                            found = 0 < name.Length && !name.Contains("$(") ? name : null;
                        }
                    }
                }
                return found;
            }
            catch (Exception)
            {
                return null;
            }
        }

        internal static object Plain(JsonElement node)
        {
            switch (node.ValueKind)
            {
                case JsonValueKind.Object:
                    var map = new Dictionary<string, object>();
                    foreach (JsonProperty prop in node.EnumerateObject())
                    {
                        map[prop.Name] = Plain(prop.Value);
                    }
                    return map;
                case JsonValueKind.Array:
                    var list = new List<object>();
                    foreach (JsonElement item in node.EnumerateArray())
                    {
                        list.Add(Plain(item));
                    }
                    return list;
                case JsonValueKind.String:
                    return node.GetString();
                case JsonValueKind.Number:
                    return node.TryGetInt64(out long whole) ? whole : (object)node.GetDouble();
                case JsonValueKind.True:
                    return true;
                case JsonValueKind.False:
                    return false;
                default:
                    return null;
            }
        }

        private static void WriteJson(object value, StringBuilder out_)
        {
            if (null == value)
            {
                out_.Append("null");
            }
            else if (value is string text)
            {
                Quote(text, out_);
            }
            else if (value is bool flag)
            {
                out_.Append(flag ? "true" : "false");
            }
            else if (Descriptor.IsNumber(value))
            {
                double num = Convert.ToDouble(value, CultureInfo.InvariantCulture);
                out_.Append(double.IsNaN(num) || double.IsInfinity(num) ? "null" : NumberText(value));
            }
            else if (value is IDictionary map)
            {
                out_.Append('{');
                bool first = true;
                foreach (DictionaryEntry entry in map)
                {
                    if (!first)
                    {
                        out_.Append(',');
                    }
                    first = false;
                    Quote(Convert.ToString(entry.Key, CultureInfo.InvariantCulture), out_);
                    out_.Append(':');
                    WriteJson(entry.Value, out_);
                }
                out_.Append('}');
            }
            else if (value is IList list)
            {
                out_.Append('[');
                bool first = true;
                foreach (object item in list)
                {
                    if (!first)
                    {
                        out_.Append(',');
                    }
                    first = false;
                    WriteJson(item, out_);
                }
                out_.Append(']');
            }
            else
            {
                Quote(Convert.ToString(value, CultureInfo.InvariantCulture), out_);
            }
        }

        // JSON.stringify's escapes, a lone surrogate included.
        internal static void Quote(string text, StringBuilder out_)
        {
            out_.Append('"');
            for (int i = 0; i < text.Length; i++)
            {
                char c = text[i];
                if (char.IsHighSurrogate(c) && i + 1 < text.Length && char.IsLowSurrogate(text[i + 1]))
                {
                    out_.Append(c).Append(text[++i]);
                }
                else if ('"' == c)
                {
                    out_.Append("\\\"");
                }
                else if ('\\' == c)
                {
                    out_.Append("\\\\");
                }
                else if ('\b' == c)
                {
                    out_.Append("\\b");
                }
                else if ('\f' == c)
                {
                    out_.Append("\\f");
                }
                else if ('\n' == c)
                {
                    out_.Append("\\n");
                }
                else if ('\r' == c)
                {
                    out_.Append("\\r");
                }
                else if ('\t' == c)
                {
                    out_.Append("\\t");
                }
                else if (0x20 > c || char.IsSurrogate(c))
                {
                    out_.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
                }
                else
                {
                    out_.Append(c);
                }
            }
            out_.Append('"');
        }
    }
}

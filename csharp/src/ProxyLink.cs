// The link to the local proxy, a port of ProxyLink in
// typescript/src/attach.ts. One lock stands in for the canonical's single
// thread; a warning waits for its release, as the event it emits comes back
// to QueueEvent through the buffer's tap. Each call has a connection of its
// own, and its deadline and the caller's signal end it by disposing the answer.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Voxgig.Station
{
    /// <summary>What the proxy bound an instance to at registration (station-attach.md §2).</summary>
    internal sealed class ProxyBinding
    {
        internal readonly string State;
        internal readonly string Resolve;
        internal readonly double TtlSeconds;
        internal readonly double GrantTtlSeconds;
        internal readonly string Grant;
        internal readonly object Carries;
        // What the long-poll holds from; an approval or a revocation moves it.
        internal readonly double? Version;

        internal ProxyBinding(object raw)
        {
            State = Descriptor.GetProp(raw, "state") as string ?? "";
            Resolve = Descriptor.GetProp(raw, "resolve") as string ?? "library";
            TtlSeconds = Seconds(Descriptor.GetProp(raw, "ttlSeconds"));
            GrantTtlSeconds = Seconds(Descriptor.GetProp(raw, "grantTtlSeconds"));
            Grant = Descriptor.GetProp(raw, "grant") as string;
            Carries = Descriptor.GetProp(raw, "carries");
            Version = Number(Descriptor.GetProp(raw, "version"));
        }

        internal static double? Number(object raw)
        {
            return raw is long whole ? whole : raw is double real ? real : (double?)null;
        }

        private static double Seconds(object raw)
        {
            return raw is long whole ? whole : raw is double real ? real : 0;
        }
    }

    // A create() clone runs under its own ref; instance is the declared one the
    // proxy's config names (design 6.1).
    internal sealed class ProxySession
    {
        internal readonly string Id;
        internal readonly string Ref;
        internal readonly string Instance;
        internal readonly ProxyBinding Binding;
        internal readonly long At;
        internal readonly long Seq;
        internal CancellationTokenSource Poll;

        internal ProxySession(string id, string @ref, string instance, ProxyBinding binding,
            long at, long seq)
        {
            Id = id;
            Ref = @ref;
            Instance = instance;
            Binding = binding;
            At = at;
            Seq = seq;
        }

        internal void Unfollow()
        {
            if (null != Poll)
            {
                Poll.Cancel();
                Poll = null;
            }
        }
    }

    internal sealed class ProxyLink
    {
        private static readonly HashSet<string> Undelivered = new HashSet<string>(StringComparer.Ordinal)
        {
            "ECONNREFUSED", "ENOTFOUND", "EHOSTUNREACH", "ENETUNREACH", "EADDRNOTAVAIL",
        };

        // Node's codes, by the platform's socket error.
        private static readonly Dictionary<SocketError, string> Errno = new Dictionary<SocketError, string>
        {
            [SocketError.ConnectionRefused] = "ECONNREFUSED",
            [SocketError.ConnectionReset] = "ECONNRESET",
            [SocketError.HostNotFound] = "ENOTFOUND",
            [SocketError.NoData] = "ENOTFOUND",
            [SocketError.TryAgain] = "EAI_AGAIN",
            [SocketError.HostUnreachable] = "EHOSTUNREACH",
            [SocketError.NetworkUnreachable] = "ENETUNREACH",
            [SocketError.AddressNotAvailable] = "EADDRNOTAVAIL",
            [SocketError.Shutdown] = "EPIPE",
            [SocketError.TimedOut] = "ETIMEDOUT",
        };

        // The proxy is reached directly, whatever the environment's proxy settings.
        // A pooled connection is reused even after a request sent Connection:
        // close, and a disposed answer is drained, up to the handler's drain
        // timeout, before its connection closes. So the pool keeps no connection and drains
        // none: each call has its own, and a deadline ends a read at once.
        private static readonly HttpClient Client = new HttpClient(new SocketsHttpHandler
        {
            UseProxy = false,
            UseCookies = false,
            AllowAutoRedirect = false,
            AutomaticDecompression = DecompressionMethods.None,
            PooledConnectionLifetime = TimeSpan.Zero,
            MaxResponseDrainSize = 0,
        })
        {
            Timeout = System.Threading.Timeout.InfiniteTimeSpan,
        };

        private sealed class Known
        {
            internal readonly Dictionary<string, object> Descriptor;
            internal readonly string Instance;

            internal Known(Dictionary<string, object> descriptor, string instance)
            {
                Descriptor = descriptor;
                Instance = instance;
            }
        }

        /// <summary>
        /// What a forward came to, by kind: response, refused, lost, aborted by the
        /// caller's signal, or failed reading a relayed body.
        /// </summary>
        internal sealed class Forwarded
        {
            internal readonly string Kind;
            internal readonly Dictionary<string, object> Response;
            internal readonly int Status;
            internal readonly string Refused;
            internal readonly string Message;
            internal readonly bool Delivered;
            internal readonly Exception Err;
            internal readonly long? Read;

            private Forwarded(string kind, Dictionary<string, object> response, int status,
                string refused, string message, bool delivered, Exception err, long? read = null)
            {
                Kind = kind;
                Response = response;
                Status = status;
                Refused = refused;
                Message = message;
                Delivered = delivered;
                Err = err;
                Read = read;
            }

            internal static Forwarded Answered(int status, Dictionary<string, object> response, long? read)
            {
                return new Forwarded("response", response, status, null, null, false, null, read);
            }

            internal static Forwarded RefusedWith(string code, string message)
            {
                return new Forwarded("refused", null, 0, code, message, false, null);
            }

            internal static Forwarded Lost(bool delivered, string message)
            {
                return new Forwarded("lost", null, 0, null, message, delivered, null);
            }

            internal static Forwarded Aborted()
            {
                return new Forwarded("aborted", null, 0, null, null, false, null);
            }

            internal static Forwarded Failed(Exception err)
            {
                return new Forwarded("failed", null, 0, null, null, false, err);
            }

            internal Attach.Outcome Outcome()
            {
                return "lost" == Kind ? Attach.Outcome.LostWith(Delivered) : Attach.Outcome.RefusedWith(Refused);
            }
        }

        private sealed class Reply
        {
            internal readonly int Status;
            internal readonly List<string> Pairs;
            internal readonly byte[] Body;

            internal Reply(int status, List<string> pairs, byte[] body)
            {
                Status = status;
                Pairs = pairs;
                Body = body;
            }
        }

        /// <summary>A call that came to nothing, named as the canonical's describe() names it.</summary>
        internal sealed class WireFailure : IOException
        {
            internal readonly string Code;
            internal readonly bool Aborted;

            internal WireFailure(string code, bool aborted = false) : base(code)
            {
                Code = code;
                Aborted = aborted;
            }
        }

        private readonly object gate = new object();
        private int depth;
        private readonly List<string> warns = new List<string>();
        private readonly Action<string> warn;
        private readonly string app;
        private readonly string mode;

        private string state = "probing";
        private string cause = "";
        private readonly string url = "";
        private readonly string root;
        private string token;
        private TaskCompletionSource<bool> probing;
        private bool everAttached;
        private long nextProbe = Stopwatch.GetTimestamp();
        private int backoff = Attach.BackoffMin;

        private readonly Dictionary<string, Known> known = new Dictionary<string, Known>();
        private Dictionary<string, ProxySession> sessions = new Dictionary<string, ProxySession>();
        private Dictionary<string, TaskCompletionSource<ProxySession>> registering =
            new Dictionary<string, TaskCompletionSource<ProxySession>>();
        private long seq;

        private readonly Queue<string[]> queue = new Queue<string[]>();
        private long drops;
        private TaskCompletionSource<bool> flushing;
        private bool closing;
        private Timer flushTimer;
        private Beat beat;

        internal ProxyLink(string proxy, Action<string> warn, string app)
        {
            this.warn = warn;
            this.app = app ?? "";
            mode = "require" == proxy ? "require" : "auto";
            string held = Attach.ReadToken();
            Attach.Opening open = Attach.OpeningFor(proxy,
                Environment.GetEnvironmentVariable("VOXGIG_STATION_URL"), null != held);
            if ("off" != open.Link)
            {
                url = open.Url;
            }
            root = Attach.HttpBase(url);
            Locked(() =>
            {
                token = held;
                if ("off" == open.Link)
                {
                    state = "closed";
                }
                else if ("solo" == open.Link)
                {
                    SoloLocked(open.Cause);
                }
                else
                {
                    ProbeLocked();
                }
            });
        }

        internal string Url => url;

        /// <summary>The state Route reads; a probe that outlived its wait counts as failed once settled.</summary>
        internal string LinkState(bool settled)
        {
            return Locked(() => "closed" == state || (settled && "probing" == state) ? "solo" : state);
        }

        internal bool IsAttached => Locked(() => "attached" == state);

        internal string CurrentCause => Locked(() => cause);

        /// <summary>Attached within the wait? A probe that already failed answers at once.</summary>
        internal bool Attached(int wait)
        {
            TaskCompletionSource<bool> pending = null;
            bool now = Locked(() =>
            {
                MaybeReprobeLocked();
                pending = probing;
                return "attached" == state;
            });
            return now || (null != pending && Within(pending.Task, wait, false));
        }

        internal void Bind(string @ref, Dictionary<string, object> descriptor, string instance)
        {
            Locked(() =>
            {
                known[@ref] = new Known(descriptor, instance ?? @ref);
                if ("attached" == state)
                {
                    SessionStartLocked(@ref);
                }
            });
        }

        /// <summary>A lost proxy is probed again, with backoff, without making anyone wait.</summary>
        internal void Poke()
        {
            Locked(MaybeReprobeLocked);
        }

        internal ProxySession Session(string @ref, int wait)
        {
            ProxySession have = null;
            TaskCompletionSource<ProxySession> pending = Locked(() =>
                sessions.TryGetValue(@ref, out have) ? null : SessionStartLocked(@ref));
            return null != have ? have : Within(pending.Task, wait, null);
        }

        /// <summary>A fresh session and grant (station-attach.md §3: a grant renews only by re-registering).</summary>
        internal ProxySession Renew(string @ref)
        {
            ProxySession old = Locked(() =>
            {
                if (!sessions.Remove(@ref, out ProxySession was))
                {
                    return null;
                }
                was.Unfollow();
                return was;
            });
            if (null != old)
            {
                Spawn(() => End(old.Id));
            }
            return Session(@ref, Attach.AttachWait);
        }

        internal bool Ageing(ProxySession s)
        {
            double ttl = s.Binding.GrantTtlSeconds;
            return 0 < ttl && Stopwatch.GetElapsedTime(s.At).TotalMilliseconds > ttl * 1000 * 2 / 3;
        }

        /// <summary>Lost after attaching (design 14): solo now, and probe again with backoff.</summary>
        internal void Lose(string why)
        {
            Locked(() => LoseLocked(why));
        }

        internal void QueueEvent(Dictionary<string, object> ev, string @ref)
        {
            Locked(() =>
            {
                if ("closed" == state || ("solo" == state && !Attach.Reprobes(mode, everAttached)))
                {
                    return;
                }
                queue.Enqueue(new[] { Attach.JsonText(ev), @ref });
                while (queue.Count > Attach.QueueMax)
                {
                    queue.Dequeue();
                    drops++;
                }
                ScheduleFlushLocked();
            });
        }

        internal Dictionary<string, object> Status()
        {
            return Locked(() =>
            {
                var out_ = new Dictionary<string, object> { ["url"] = url, ["state"] = state };
                if (0 != cause.Length)
                {
                    out_["cause"] = cause;
                }
                var held = new List<ProxySession>(sessions.Values);
                held.Sort((a, b) => string.CompareOrdinal(a.Ref, b.Ref));
                var rows = new List<object>();
                foreach (ProxySession s in held)
                {
                    rows.Add(new Dictionary<string, object>
                    {
                        ["instance"] = s.Ref,
                        ["state"] = s.Binding.State,
                        ["resolve"] = s.Binding.Resolve,
                    });
                }
                out_["sessions"] = rows;
                out_["events"] = new Dictionary<string, object>
                {
                    ["queued"] = (long)queue.Count,
                    ["dropped"] = drops,
                };
                return out_;
            });
        }

        internal void Close()
        {
            string was = Locked(() =>
            {
                if ("closed" == state)
                {
                    return null;
                }
                closing = true;
                StopTimersLocked();
                foreach (ProxySession s in sessions.Values)
                {
                    s.Unfollow();
                }
                return state;
            });
            if (null == was)
            {
                return;
            }
            if ("attached" == was)
            {
                TaskCompletionSource<bool> done = Future<bool>();
                Spawn(() =>
                {
                    try
                    {
                        Flush();
                        var inFlight = Locked(() =>
                            new List<TaskCompletionSource<ProxySession>>(registering.Values));
                        EachSession(End);
                        // A registration still in flight ends its own session.
                        foreach (TaskCompletionSource<ProxySession> one in inFlight)
                        {
                            one.Task.Wait();
                        }
                    }
                    finally
                    {
                        done.TrySetResult(true);
                    }
                });
                Within(done.Task, Attach.CloseWait, false);
            }
            Locked(() =>
            {
                state = "closed";
                sessions = new Dictionary<string, ProxySession>();
            });
        }

        /// <summary>One operation through POST /v1/forward (station-attach.md §4 and §5).</summary>
        internal Forwarded Forward(ProxySession s, string corr, Dictionary<string, object> env,
            string grant, IList<string> redact, string credential, CancellationToken signal, bool streams)
        {
            if (signal.IsCancellationRequested)
            {
                return Forwarded.Aborted();
            }
            Dictionary<string, string> headers =
                Attach.ForwardHeaders(s.Id, s.Instance, corr, grant, redact, credential);
            Exchange ex;
            try
            {
                ex = StartExchange("POST", "/v1/forward", headers,
                    Encoding.UTF8.GetBytes(Attach.JsonText(env)), Attach.ForwardTimeout, signal);
            }
            catch (WireFailure err)
            {
                return Unanswered(err, signal);
            }

            if (null == Attach.RawHeader(ex.Pairs, "station-status"))
            {
                byte[] text;
                try
                {
                    text = ex.ReadWhole();
                }
                catch (WireFailure err)
                {
                    return Unanswered(err, signal);
                }
                Attach.Answer own = Attach.AnswerOf(ex.Pairs, text);
                if ("lost" == own.Kind)
                {
                    return Forwarded.Lost(true, "proxy answered " + ex.Status + " without an upstream status");
                }
                return Forwarded.RefusedWith(own.Code, own.Message);
            }

            // A relayed body may outlast the deadline; the caller's signal still holds.
            ex.Relayed();
            Attach.Answer answer = Attach.AnswerOf(ex.Pairs, null);
            if ("refused" == answer.Kind)
            {
                ex.Dispose();
                return Forwarded.RefusedWith(answer.Code, answer.Message);
            }
            Dictionary<string, object> upheaders = HeaderMap(answer.Headers);
            // As the SDK's own fetcher: a raw success is a stream, an empty one
            // included, and anything else is read whole.
            if (streams && answer.Status < 300)
            {
                Stream body;
                if (answer.Empty)
                {
                    ex.Dispose();
                    body = new MemoryStream(Array.Empty<byte>(), false);
                }
                else
                {
                    body = new RelayedBody(ex);
                }
                return Forwarded.Answered(answer.Status, new Dictionary<string, object>
                {
                    ["status"] = answer.Status,
                    ["statusText"] = StatusText(answer.Status),
                    ["headers"] = upheaders,
                    ["body"] = body,
                }, null);
            }
            if (answer.Empty)
            {
                ex.Dispose();
                return Forwarded.Answered(answer.Status, Fetched(answer.Status, upheaders, Array.Empty<byte>()), 0);
            }
            byte[] whole;
            try
            {
                whole = ex.ReadWhole();
            }
            catch (WireFailure err)
            {
                return signal.IsCancellationRequested || err.Aborted ? Forwarded.Aborted() : Forwarded.Failed(err);
            }
            return Forwarded.Answered(answer.Status, Fetched(answer.Status, upheaders, whole), whole.Length);
        }

        // --- the state machine ---

        private void LoseLocked(string why)
        {
            if ("attached" != state)
            {
                return;
            }
            foreach (ProxySession s in sessions.Values)
            {
                s.Unfollow();
            }
            sessions = new Dictionary<string, ProxySession>();
            registering = new Dictionary<string, TaskCompletionSource<ProxySession>>();
            SoloLocked(why);
        }

        private TaskCompletionSource<ProxySession> SessionStartLocked(string @ref)
        {
            if (registering.TryGetValue(@ref, out TaskCompletionSource<ProxySession> have))
            {
                return have;
            }
            TaskCompletionSource<ProxySession> pending = Future<ProxySession>();
            registering[@ref] = pending;
            Spawn(() =>
            {
                ProxySession s = null;
                try
                {
                    s = Register(@ref, pending);
                }
                finally
                {
                    Locked(() => SettledLocked(@ref, pending));
                    pending.TrySetResult(s);
                }
            });
            return pending;
        }

        private void SettledLocked(string @ref, TaskCompletionSource<ProxySession> pending)
        {
            if (registering.TryGetValue(@ref, out TaskCompletionSource<ProxySession> now) && now == pending)
            {
                registering.Remove(@ref);
            }
        }

        private void SoloLocked(string why)
        {
            state = "solo";
            cause = why;
            StopTimersLocked();
            if (Attach.Reprobes(mode, everAttached))
            {
                nextProbe = Stopwatch.GetTimestamp() + backoff * Stopwatch.Frequency / 1000;
                backoff = Attach.NextBackoff(backoff);
            }
            warns.Add(why);
        }

        private void MaybeReprobeLocked()
        {
            if ("solo" != state || null == root)
            {
                return;
            }
            if (!Attach.Reprobes(mode, everAttached) || Stopwatch.GetTimestamp() - nextProbe < 0)
            {
                return;
            }
            // A proxy started since the last probe may have written the token, or a new one.
            token = Attach.ReadToken();
            if (null == token)
            {
                FailedLocked("not found");
                return;
            }
            state = "probing";
            ProbeLocked();
        }

        // Nothing the far end sends may break the probe: nobody waits on it under auto.
        private void ProbeLocked()
        {
            TaskCompletionSource<bool> pending = Future<bool>();
            probing = pending;
            string held = token;
            Spawn(() =>
            {
                bool ok = false;
                try
                {
                    ok = ProbeOnce(held);
                }
                catch (Exception err)
                {
                    ok = Locked(() => FailedLocked("not found: " + Describe(err)));
                }
                finally
                {
                    pending.TrySetResult(ok);
                }
            });
        }

        private bool ProbeOnce(string held)
        {
            string nonce = Attach.Hex(RandomNumberGenerator.GetBytes(32));
            Attach.ProbeCall ask = Attach.ProbeRequest(held, nonce);
            Reply reply;
            try
            {
                reply = Call(ask.Method, ask.Path, ask.Headers, null, Attach.ProbeTimeout);
            }
            catch (WireFailure err)
            {
                string none = Attach.VerdictOf(held, nonce, null).Cause;
                return Locked(() => FailedLocked(Undelivered.Contains(err.Code) ? none : none + ": " + err.Code));
            }
            Attach.Verdict answer = Attach.VerdictOf(held, nonce, new Attach.Health(reply.Status,
                Attach.RawHeader(reply.Pairs, "station-proof"), Encoding.UTF8.GetString(reply.Body)));

            return Locked(() =>
            {
                if ("solo" == answer.Link)
                {
                    return FailedLocked(answer.Cause);
                }
                if ("closed" == state || closing)
                {
                    return false;
                }
                state = "attached";
                cause = "";
                everAttached = true;
                backoff = Attach.BackoffMin;
                var refs = new List<string>(known.Keys);
                refs.Sort(StringComparer.Ordinal);
                foreach (string @ref in refs)
                {
                    SessionStartLocked(@ref);
                }
                StartBeatLocked();
                ScheduleFlushLocked();
                return true;
            });
        }

        private bool FailedLocked(string why)
        {
            if ("closed" != state)
            {
                SoloLocked(why);
            }
            return false;
        }

        private ProxySession Register(string @ref, TaskCompletionSource<ProxySession> registration)
        {
            TaskCompletionSource<bool> pending = null;
            bool now = Locked(() =>
            {
                pending = probing;
                return "attached" == state;
            });
            if (!now && (null == pending || !pending.Task.Result))
            {
                return null;
            }
            Known one = Locked(() => known.TryGetValue(@ref, out Known found) ? found : null);
            if (null == one)
            {
                return null;
            }

            var payload = new Dictionary<string, object>
            {
                ["descriptor"] = one.Descriptor,
                ["process"] = new Dictionary<string, object>
                {
                    ["pid"] = Environment.ProcessId,
                    ["lang"] = "csharp",
                    ["app"] = app,
                },
                ["instance"] = one.Instance,
            };
            Reply reply;
            try
            {
                reply = Call("POST", "/v1/register",
                    new Dictionary<string, string> { ["content-type"] = "application/json" },
                    Encoding.UTF8.GetBytes(Attach.JsonText(payload)), Attach.CallTimeout);
            }
            catch (WireFailure err)
            {
                Lose("lost: " + err.Code);
                return null;
            }

            string text = Encoding.UTF8.GetString(reply.Body);
            object parsed = Attach.ParseJson(text);
            object id = Descriptor.GetProp(parsed, "session");
            string orphan = null;
            List<string> own = null;
            ProxySession made = Locked(() =>
            {
                if (200 != reply.Status || !(id is string sid))
                {
                    string[] failure = Attach.WireError(text);
                    LoseLocked("register refused: " + (null == failure ? "status " + reply.Status : failure[0]));
                    return null;
                }
                if ("attached" != state || closing)
                {
                    orphan = sid;
                    own = "attached" == state ? TakeOwnLocked(@ref) : null;
                    return null;
                }
                var s = new ProxySession(sid, @ref, one.Instance,
                    new ProxyBinding(Descriptor.GetProp(parsed, "binding")), Stopwatch.GetTimestamp(), ++seq);
                sessions[@ref] = s;
                // Settled with the session it publishes, so a renewal from here on registers afresh.
                SettledLocked(@ref, registration);
                StartBeatLocked();
                ScheduleFlushLocked();
                FollowLocked(s);
                return s;
            });
            if (null != orphan)
            {
                if (null != own && 0 < own.Count)
                {
                    Post(orphan, own);
                }
                End(orphan);
            }
            return made;
        }

        // The events that waited for this instance's session, which a close ends at once.
        private List<string> TakeOwnLocked(string @ref)
        {
            var own = new List<string>();
            var keep = new List<string[]>();
            foreach (string[] item in queue)
            {
                if (@ref == item[1])
                {
                    own.Add(item[0]);
                }
                else
                {
                    keep.Add(item);
                }
            }
            queue.Clear();
            foreach (string[] item in keep)
            {
                queue.Enqueue(item);
            }
            return own;
        }

        private void End(string id)
        {
            try
            {
                Call("DELETE", "/v1/session", new Dictionary<string, string> { ["station-session"] = id },
                    null, Attach.CloseWait);
            }
            catch (WireFailure)
            {
                // The session lapses at the proxy by its TTL.
            }
        }

        // --- the event queue ---

        private void ScheduleFlushLocked()
        {
            if (closing || null != flushTimer || "attached" != state || 0 == queue.Count)
            {
                return;
            }
            Timer timer = null;
            timer = new Timer(_ => Spawn(() => FlushDue(timer)), null,
                System.Threading.Timeout.Infinite, System.Threading.Timeout.Infinite);
            flushTimer = timer;
            timer.Change(Attach.FlushDelay, System.Threading.Timeout.Infinite);
        }

        private void FlushDue(Timer timer)
        {
            bool due = Locked(() =>
            {
                if (flushTimer != timer)
                {
                    return false;
                }
                flushTimer = null;
                return true;
            });
            timer.Dispose();
            if (due)
            {
                Flush();
            }
        }

        // What was queued behind a batch in flight goes once that batch settles.
        private void Flush()
        {
            TaskCompletionSource<bool> mine = Future<bool>();
            TaskCompletionSource<bool> current;
            do
            {
                current = Locked(() =>
                {
                    TaskCompletionSource<bool> have = flushing;
                    if (null == have)
                    {
                        flushing = mine;
                    }
                    return have;
                });
                if (null != current)
                {
                    current.Task.Wait();
                }
            }
            while (null != current);
            try
            {
                SendQueued();
            }
            finally
            {
                Locked(() =>
                {
                    flushing = null;
                });
                mine.TrySetResult(true);
            }
        }

        // An event goes with its instance's session; one whose instance has none
        // yet waits for it, and one with no instance goes with the oldest.
        private void SendQueued()
        {
            var ids = new List<string>();
            var batches = new Dictionary<string, List<string>>();
            bool any = Locked(() =>
            {
                if ("attached" != state || 0 == sessions.Count)
                {
                    return false;
                }
                ProxySession first = null;
                foreach (ProxySession s in sessions.Values)
                {
                    if (null == first || s.Seq < first.Seq)
                    {
                        first = s;
                    }
                }
                var keep = new List<string[]>();
                foreach (string[] item in queue)
                {
                    string @ref = item[1];
                    ProxySession s = first;
                    if (!string.IsNullOrEmpty(@ref))
                    {
                        if (sessions.TryGetValue(@ref, out ProxySession have))
                        {
                            s = have;
                        }
                        else if (known.ContainsKey(@ref))
                        {
                            s = null;
                        }
                    }
                    if (null == s)
                    {
                        keep.Add(item);
                        continue;
                    }
                    if (!batches.TryGetValue(s.Id, out List<string> lines))
                    {
                        lines = new List<string>();
                        batches[s.Id] = lines;
                        ids.Add(s.Id);
                    }
                    lines.Add(item[0]);
                }
                queue.Clear();
                foreach (string[] item in keep)
                {
                    queue.Enqueue(item);
                }
                return true;
            });
            if (!any)
            {
                return;
            }
            var posts = new List<Action>();
            foreach (string id in ids)
            {
                List<string> lines = batches[id];
                posts.Add(() => Post(id, lines));
            }
            Together(posts);
        }

        private void Post(string id, List<string> lines)
        {
            string body = 0 == lines.Count ? "" : string.Join("\n", lines) + "\n";
            Reply reply;
            try
            {
                reply = Call("POST", "/v1/events", new Dictionary<string, string>
                {
                    ["station-session"] = id,
                    ["content-type"] = "application/x-ndjson",
                }, Encoding.UTF8.GetBytes(body), Attach.CallTimeout);
            }
            catch (WireFailure)
            {
                Locked(() =>
                {
                    drops += lines.Count;
                });
                return;
            }
            Locked(() =>
            {
                if (404 == reply.Status)
                {
                    foreach (KeyValuePair<string, ProxySession> one in new List<KeyValuePair<string, ProxySession>>(sessions))
                    {
                        if (one.Value.Id == id)
                        {
                            sessions.Remove(one.Key);
                            one.Value.Unfollow();
                            SessionStartLocked(one.Key);
                        }
                    }
                }
                if (200 != reply.Status)
                {
                    drops += lines.Count;
                }
            });
        }

        // Held open while the session lives: a version that moves registers the
        // instance again, and a poll that fails waits for the next heartbeat.
        private void FollowLocked(ProxySession s)
        {
            if (closing || "attached" != state || null != s.Poll || null == s.Binding.Version
                || !sessions.TryGetValue(s.Ref, out ProxySession live) || live != s)
            {
                return;
            }
            double version = s.Binding.Version.Value;
            var poll = new CancellationTokenSource();
            s.Poll = poll;
            string path = "/v1/policy/" + Uri.EscapeDataString(s.Instance) + "?version="
                + Attach.NumberText(version);
            Spawn(() =>
            {
                double? answered = null;
                try
                {
                    Exchange ex = StartExchange("GET", path, new Dictionary<string, string>(), null,
                        Attach.PollTimeout, poll.Token);
                    byte[] text = ex.ReadWhole();
                    if (200 == ex.Status)
                    {
                        answered = ProxyBinding.Number(Descriptor.GetProp(
                            Attach.ParseJson(Encoding.UTF8.GetString(text)), "version"));
                    }
                }
                catch (Exception)
                {
                    // Followed again at the next heartbeat.
                }
                bool moved = Locked(() =>
                {
                    if (s.Poll == poll)
                    {
                        s.Poll = null;
                    }
                    if (null == answered || closing
                        || !sessions.TryGetValue(s.Ref, out ProxySession now) || now != s)
                    {
                        return false;
                    }
                    if (answered.Value != version)
                    {
                        return true;
                    }
                    FollowLocked(s);
                    return false;
                });
                if (moved)
                {
                    Renew(s.Ref);
                }
            });
        }

        // Every third of the shortest session TTL, so none lapses while idle.
        private void StartBeatLocked()
        {
            if ("attached" != state)
            {
                return;
            }
            double every = 60000.0;
            foreach (ProxySession s in sessions.Values)
            {
                if (0 < s.Binding.TtlSeconds)
                {
                    every = Math.Min(every, s.Binding.TtlSeconds * 1000 / 3);
                }
            }
            long interval = (long)Math.Max(every, 1);
            if (null != beat)
            {
                if (interval >= beat.Every)
                {
                    return;
                }
                beat.Stop();
            }
            beat = new Beat(this, interval);
            beat.Next();
        }

        private sealed class Beat
        {
            internal readonly long Every;
            private readonly ProxyLink link;
            private readonly object gate = new object();
            private bool stopped;
            private Timer pending;

            internal Beat(ProxyLink link, long every)
            {
                this.link = link;
                Every = every;
            }

            internal void Next()
            {
                lock (gate)
                {
                    if (stopped)
                    {
                        return;
                    }
                    pending?.Dispose();
                    pending = new Timer(_ => Spawn(Run), null, Every, System.Threading.Timeout.Infinite);
                }
            }

            internal void Stop()
            {
                lock (gate)
                {
                    stopped = true;
                    pending?.Dispose();
                }
            }

            private bool Live()
            {
                lock (gate)
                {
                    return !stopped;
                }
            }

            private void Run()
            {
                if (!Live())
                {
                    return;
                }
                link.Locked(() =>
                {
                    foreach (ProxySession s in link.sessions.Values)
                    {
                        link.FollowLocked(s);
                    }
                });
                link.Flush();
                link.EachSession(id => link.Post(id, new List<string>()));
                Next();
            }
        }

        private void StopTimersLocked()
        {
            if (null != flushTimer)
            {
                flushTimer.Dispose();
                flushTimer = null;
            }
            if (null != beat)
            {
                beat.Stop();
                beat = null;
            }
        }

        private void EachSession(Action<string> fn)
        {
            var calls = new List<Action>();
            Locked(() =>
            {
                foreach (ProxySession s in sessions.Values)
                {
                    string id = s.Id;
                    calls.Add(() => fn(id));
                }
            });
            Together(calls);
        }

        // --- the lock ---

        private void Locked(Action work)
        {
            Locked(() =>
            {
                work();
                return true;
            });
        }

        // The outermost release hands the warnings out, once nothing is held.
        private T Locked<T>(Func<T> work)
        {
            List<string> due = null;
            try
            {
                lock (gate)
                {
                    depth++;
                    try
                    {
                        return work();
                    }
                    finally
                    {
                        depth--;
                        if (0 == depth && 0 < warns.Count)
                        {
                            due = new List<string>(warns);
                            warns.Clear();
                        }
                    }
                }
            }
            finally
            {
                if (null != due)
                {
                    foreach (string one in due)
                    {
                        warn(one);
                    }
                }
            }
        }

        // --- the wire ---

        /// <summary>One call to the proxy, read whole within the timeout.</summary>
        private Reply Call(string method, string path, Dictionary<string, string> headers, byte[] body,
            int timeout)
        {
            Exchange ex = StartExchange(method, path, headers, body, timeout, CancellationToken.None);
            byte[] text = ex.ReadWhole();
            return new Reply(ex.Status, ex.Pairs, text);
        }

        private Exchange StartExchange(string method, string path, Dictionary<string, string> headers,
            byte[] body, int timeout, CancellationToken signal)
        {
            if (null == root)
            {
                throw new WireFailure("no proxy URL");
            }
            string held = Locked(() => token);
            return Exchange.Start(root, method, path, Attach.WireHeaders(held ?? "", path, headers),
                body, timeout, signal);
        }

        private static Forwarded Unanswered(WireFailure err, CancellationToken signal)
        {
            if (signal.IsCancellationRequested || err.Aborted)
            {
                return Forwarded.Aborted();
            }
            return Forwarded.Lost(!Undelivered.Contains(err.Code), err.Code);
        }

        /// <summary>Node's code for a socket error where there is one, as the canonical gives.</summary>
        internal static string Describe(Exception err)
        {
            switch (err)
            {
                case null:
                    return "ECONNRESET";
                case WireFailure failure:
                    return failure.Code;
                case HttpRequestException sent when HttpRequestError.NameResolutionError == sent.HttpRequestError:
                    return "ENOTFOUND";
                case HttpRequestException sent when HttpRequestError.ResponseEnded == sent.HttpRequestError:
                    return "ECONNRESET";
                case HttpIOException read when HttpRequestError.ResponseEnded == read.HttpRequestError:
                    return "answer cut short";
            }
            for (Exception at = err; null != at; at = at.InnerException)
            {
                if (at is SocketException socket && Errno.TryGetValue(socket.SocketErrorCode, out string code))
                {
                    return code;
                }
            }
            return string.IsNullOrEmpty(err.Message) ? err.GetType().Name : err.Message;
        }

        internal static Dictionary<string, object> HeaderMap(List<string[]> pairs)
        {
            var out_ = new Dictionary<string, object>();
            foreach (string[] pair in pairs)
            {
                out_[pair[0]] = out_.TryGetValue(pair[0], out object have) ? have + ", " + pair[1] : pair[1];
            }
            return out_;
        }

        /// <summary>The answer as the SDK's own fetcher shapes one it read whole.</summary>
        internal static Dictionary<string, object> Fetched(int status, Dictionary<string, object> headers,
            byte[] body)
        {
            string text = TextOf(body, headers.TryGetValue("content-type", out object type) ? type as string : null);
            object parsed = null;
            bool unreadable = false;
            if (!string.IsNullOrWhiteSpace(text))
            {
                try
                {
                    using (JsonDocument doc = JsonDocument.Parse(text))
                    {
                        parsed = Attach.Plain(doc.RootElement);
                    }
                }
                catch (Exception)
                {
                    unreadable = true;
                }
            }
            object json = parsed;
            return new Dictionary<string, object>
            {
                ["status"] = status,
                ["statusText"] = StatusText(status),
                ["headers"] = headers,
                ["json"] = (Func<object>)(() => json),
                ["body"] = text,
                ["unreadable"] = unreadable,
            };
        }

        // Decoded as HttpContent decodes the SDK's own answers: the charset named,
        // else a byte order mark, else UTF-8.
        private static string TextOf(byte[] body, string type)
        {
            using (var content = new ByteArrayContent(body))
            {
                if (null != type)
                {
                    content.Headers.TryAddWithoutValidation("content-type", type);
                }
                try
                {
                    return content.ReadAsStringAsync().GetAwaiter().GetResult();
                }
                catch (InvalidOperationException)
                {
                    return Encoding.UTF8.GetString(body);
                }
            }
        }

        // The bytes behind text decoded as TextOf decodes it.
        internal static long Encoded(string text, string type)
        {
            Encoding encoding = Encoding.UTF8;
            if (null != type && MediaTypeHeaderValue.TryParse(type, out MediaTypeHeaderValue media)
                && !string.IsNullOrEmpty(media.CharSet))
            {
                try
                {
                    encoding = Encoding.GetEncoding(media.CharSet.Trim('"'));
                }
                catch (ArgumentException)
                {
                }
            }
            return encoding.GetByteCount(text);
        }

        // The platform's phrase, as a server that sends the standard one gives it.
        internal static string StatusText(int status)
        {
            using (var phrase = new HttpResponseMessage((HttpStatusCode)status))
            {
                return phrase.ReasonPhrase ?? "";
            }
        }

        // --- threads ---

        // A thread of its own, as each blocks on the wire or on another's answer.
        private static void Spawn(Action work)
        {
            var thread = new Thread(() =>
            {
                try
                {
                    work();
                }
                catch (Exception)
                {
                    // Each spawned task settles what waits on it in a finally.
                }
            })
            {
                IsBackground = true,
                Name = "station-link",
            };
            thread.Start();
        }

        private static void Together(List<Action> calls)
        {
            if (0 == calls.Count)
            {
                return;
            }
            if (1 == calls.Count)
            {
                calls[0]();
                return;
            }
            var all = new List<Task>();
            foreach (Action call in calls)
            {
                TaskCompletionSource<bool> done = Future<bool>();
                all.Add(done.Task);
                Spawn(() =>
                {
                    try
                    {
                        call();
                    }
                    finally
                    {
                        done.TrySetResult(true);
                    }
                });
            }
            Task.WaitAll(all.ToArray());
        }

        private static TaskCompletionSource<T> Future<T>()
        {
            return new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        }

        internal static T Within<T>(Task<T> pending, int wait, T otherwise)
        {
            try
            {
                return pending.Wait(Math.Max(0, wait)) ? pending.Result : otherwise;
            }
            catch (AggregateException)
            {
                return otherwise;
            }
        }

        // --- one exchange ---

        // One call: its own connection, the request, and the answer's head. The
        // deadline and the caller's signal end it by disposing the answer, which
        // is what ends a read already blocked on it.
        private sealed class Exchange : IDisposable
        {
            internal int Status;
            internal List<string> Pairs = new List<string>();

            private readonly object gate = new object();
            private readonly CancellationTokenSource stop = new CancellationTokenSource();
            private readonly CancellationToken signal;
            private readonly Timer timer;
            private CancellationTokenRegistration onSignal;
            private CancellationTokenRegistration onStop;
            private HttpRequestMessage request;
            private HttpResponseMessage response;
            private Stream body;
            private WireFailure failed;
            private bool ended;
            private bool timedOut;
            private bool relayed;
            private bool done;

            private Exchange(int timeout, CancellationToken signal)
            {
                this.signal = signal;
                timer = new Timer(_ => Fire(), null, System.Threading.Timeout.Infinite,
                    System.Threading.Timeout.Infinite);
                onSignal = signal.Register(Halt);
                timer.Change(timeout, System.Threading.Timeout.Infinite);
            }

            internal static Exchange Start(string root, string method, string path,
                Dictionary<string, string> headers, byte[] body, int timeout, CancellationToken signal)
            {
                var ex = new Exchange(timeout, signal);
                try
                {
                    ex.request = Request(root, method, path, headers, body);
                    ex.response = Client.Send(ex.request, HttpCompletionOption.ResponseHeadersRead, ex.stop.Token);
                    ex.Status = (int)ex.response.StatusCode;
                    ex.Pairs = RawPairs(ex.response);
                    ex.onStop = ex.stop.Token.Register(ex.Cut);
                    return ex;
                }
                catch (Exception err)
                {
                    WireFailure why = ex.Why(err);
                    ex.Dispose();
                    throw why;
                }
            }

            private static HttpRequestMessage Request(string root, string method, string path,
                Dictionary<string, string> headers, byte[] body)
            {
                var request = new HttpRequestMessage(new HttpMethod(method), root + path);
                request.Headers.ConnectionClose = true;
                if (null != body)
                {
                    request.Content = new ByteArrayContent(body);
                }
                foreach (KeyValuePair<string, string> header in headers)
                {
                    HttpHeaders into = "content-type" == header.Key && null != request.Content
                        ? request.Content.Headers
                        : request.Headers;
                    if (!into.TryAddWithoutValidation(header.Key, header.Value))
                    {
                        throw new WireFailure("header " + header.Key + " cannot be sent");
                    }
                }
                return request;
            }

            // The answer's header lines as received, names and values in turn.
            private static List<string> RawPairs(HttpResponseMessage response)
            {
                var pairs = new List<string>();
                foreach (KeyValuePair<string, HeaderStringValues> header in response.Headers.NonValidated)
                {
                    foreach (string value in header.Value)
                    {
                        pairs.Add(header.Key);
                        pairs.Add(value);
                    }
                }
                foreach (KeyValuePair<string, HeaderStringValues> header in response.Content.Headers.NonValidated)
                {
                    foreach (string value in header.Value)
                    {
                        pairs.Add(header.Key);
                        pairs.Add(value);
                    }
                }
                return pairs;
            }

            /// <summary>The body as it arrives, from one reader; a failure repeats on every later read.</summary>
            internal int Read(byte[] into, int offset, int count)
            {
                if (null != failed)
                {
                    throw failed;
                }
                if (ended || 0 == count)
                {
                    return 0;
                }
                int got;
                try
                {
                    body ??= response.Content.ReadAsStream();
                    got = body.Read(into, offset, count);
                }
                catch (Exception err)
                {
                    failed = Why(err);
                    Dispose();
                    throw failed;
                }
                if (0 == got)
                {
                    // A disposed answer can read as ended rather than fail.
                    if (stop.IsCancellationRequested)
                    {
                        failed = Why(null);
                        Dispose();
                        throw failed;
                    }
                    ended = true;
                    Dispose();
                }
                return got;
            }

            internal byte[] ReadWhole()
            {
                try
                {
                    var whole = new MemoryStream();
                    var buffer = new byte[16384];
                    for (int got = Read(buffer, 0, buffer.Length); 0 < got; got = Read(buffer, 0, buffer.Length))
                    {
                        whole.Write(buffer, 0, got);
                    }
                    return whole.ToArray();
                }
                finally
                {
                    Dispose();
                }
            }

            internal void Relayed()
            {
                lock (gate)
                {
                    relayed = true;
                }
                timer.Dispose();
            }

            internal WireFailure Why(Exception err)
            {
                if (err is WireFailure known)
                {
                    return known;
                }
                if (signal.IsCancellationRequested)
                {
                    return new WireFailure("request aborted", true);
                }
                lock (gate)
                {
                    if (timedOut)
                    {
                        return new WireFailure("timed out");
                    }
                }
                return new WireFailure(Describe(err));
            }

            private void Fire()
            {
                lock (gate)
                {
                    if (done || relayed)
                    {
                        return;
                    }
                    timedOut = true;
                }
                Halt();
            }

            private void Halt()
            {
                try
                {
                    stop.Cancel();
                }
                catch (Exception)
                {
                    // What a cancellation interrupts reports itself to its own caller.
                }
            }

            private void Cut()
            {
                response?.Dispose();
            }

            public void Dispose()
            {
                lock (gate)
                {
                    if (done)
                    {
                        return;
                    }
                    done = true;
                }
                timer.Dispose();
                onSignal.Dispose();
                onStop.Dispose();
                response?.Dispose();
                request?.Dispose();
            }
        }

        /// <summary>A relayed body the SDK reads as it goes; disposing it ends the exchange.</summary>
        private sealed class RelayedBody : Stream
        {
            private readonly Exchange ex;
            private volatile bool closed;

            internal RelayedBody(Exchange ex)
            {
                this.ex = ex;
            }

            public override bool CanRead => !closed;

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
                ValidateBufferArguments(buffer, offset, count);
                if (closed)
                {
                    throw new ObjectDisposedException(nameof(RelayedBody));
                }
                return ex.Read(buffer, offset, count);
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
                closed = true;
                ex.Dispose();
                base.Dispose(disposing);
            }
        }
    }
}

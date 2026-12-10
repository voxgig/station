// typescript/test/event.test.ts's 'http-event bytes', against the bodies a
// C# SDK's fetcher returns: text it has read in full, or a stream it has
// not. java/test/com/voxgig/station/BytesTest.java is the suite this one
// ports.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

using Voxgig.Station;

internal static partial class Program
{
    private static void BytesCases()
    {
        TestCase("bytes of a body with no length are counted as the sdk reads it", () =>
        {
            Station st = OffStation();
            var h = new Harness(st, "vault", Answering(n => Map("status", 200, "headers", Map(),
                "body", new Chunks("{\"a\":", "\"café\"", "}"))));
            Stream body = BodyOf(h, null);
            Eq(StatusBytes(st), Vals(), "not before the body ends");
            Pause(200);
            Eq(Encoding.UTF8.GetString(ReadAll(body)), "{\"a\":\"café\"}", "body");
            Eq(StatusBytes(st), Vals("200:13"), "twelve characters, one of them two bytes");
            long took = Convert.ToInt64(HttpOf(HttpEvents(st)[0])["durationMs"], CultureInfo.InvariantCulture);
            Check(150 > took, "timed to the headers, not the body: " + took + "ms");
        });

        TestCase("a cancelled read of a body with no length ends the read waiting on it", () =>
        {
            Station st = OffStation();
            var h = new Harness(st, "vault", Answering(n => Map("status", 200, "headers", Map(),
                "body", new Stalled())));
            var reads = new List<Func<Stream, CancellationToken, Task<int>>>
            {
                (body, token) => body.ReadAsync(new byte[8], 0, 8, token),
                (body, token) => body.ReadAsync(new Memory<byte>(new byte[8]), token).AsTask(),
            };
            foreach (Func<Stream, CancellationToken, Task<int>> read in reads)
            {
                Stream body = BodyOf(h, null);
                Cleanup(body.Dispose);
                var signal = new CancellationTokenSource();
                Cleanup(signal.Dispose);
                Task<int> waiting = read(body, signal.Token);
                Pause(100);
                Check(!waiting.IsCompleted, "the read waits on the body");
                signal.Cancel();
                Until("the cancelled read ends", 3000, () => waiting.IsCompleted);
                Check(waiting.IsCanceled, "cancelled: " + waiting.Status);
            }
            Eq(StatusBytes(st), Vals("200:0", "200:0"), "each event goes when its read fails");
        });

        TestCase("bytes of a declared content-length are reported at once", () =>
        {
            Station st = OffStation();
            var h = new Harness(st, "vault", Answering(n => Map("status", 201,
                "headers", Map("content-length", "7"), "body", new Chunks("{\"a\":1}"))));
            BodyOf(h, null);
            Eq(StatusBytes(st), Vals("201:7"), "the body unread");
        });

        TestCase("bytes of text read in full are its length and the mock's are none", () =>
        {
            Station st = OffStation();
            var h = new Harness(st, "vault", Answering(n => 1 == n
                ? Map("status", 200, "headers", Map(), "body", "café")
                : Map("status", 200, "body", Encoding.UTF8.GetBytes("not-used"))));
            for (int at = 0; at < 2; at++)
            {
                h.Fetch("https://h/x", Map("method", "GET"), null);
            }
            Eq(StatusBytes(st), Vals("200:5", "200:0"),
                "bytes, not characters; and the mock's body is no response's");
        });

        TestCase("bytes of text read in full are counted in the charset its type names", () =>
        {
            Station st = OffStation();
            var h = new Harness(st, "vault", Answering(n => Map("status", 200,
                "headers", Map("content-type", "text/plain; charset=iso-8859-1"), "body", "café")));
            h.Fetch("https://h/x", Map("method", "GET"), null);
            Eq(StatusBytes(st), Vals("200:4"), "one byte a character in latin1");
        });

        TestCase("bytes are counted however the sdk reads the body", () =>
        {
            Station st = OffStation();
            byte[] text = Encoding.UTF8.GetBytes("one\ntwo\nthree\nfour\nfive\nsix\n");
            var h = new Harness(st, "vault", Answering(n => Map("status", 200, "headers", Map(),
                "body", new MemoryStream(text))));
            Stream body = BodyOf(h, null);
            var got = new MemoryStream();
            got.WriteByte((byte)body.ReadByte());
            var into = new byte[6];
            got.Write(into, 1, body.Read(into, 1, 4));
            var three = new byte[3];
            body.ReadExactly(three);
            got.Write(three);
            var two = new byte[2];
            got.Write(two, 0, body.ReadAsync(new Memory<byte>(two)).AsTask().GetAwaiter().GetResult());
            Eq(StatusBytes(st), Vals(), "not before the end");
            body.CopyTo(got);
            Eq(Encoding.UTF8.GetString(got.ToArray()), Encoding.UTF8.GetString(text), "body");
            Eq(StatusBytes(st), Vals("200:" + text.Length), "every read counted");
        });

        TestCase("a body a using block leaves is counted at its disposal", () =>
        {
            Station st = OffStation();
            var made = new List<Chunks>();
            var h = new Harness(st, "vault", Numbering(made));
            using (Stream body = BodyOf(h, null))
            {
                ReadOnce(body);
            }
            Eq(StatusBytes(st), Vals("501:1"), "at the disposal");
            Check(made[0].Closed, "the disposal reaches the body");
        });

        TestCase("a whole read ends the body and an empty one does not", () =>
        {
            Station st = OffStation();
            var h = new Harness(st, "vault", Numbering(new List<Chunks>()));
            Stream body = BodyOf(h, null);
            Eq(body.Read(new byte[0], 0, 0), 0, "a read of nothing");
            Eq(StatusBytes(st), Vals(), "a read of nothing ends nothing");
            var whole = new MemoryStream();
            body.CopyTo(whole);
            Eq(Encoding.UTF8.GetString(whole.ToArray()), "x" + new string('y', 10), "whole");
            Eq(StatusBytes(st), Vals("501:11"), "at the whole read");
        });

        TestCase("bytes of a body left unread are reported at the next request or the end", () =>
        {
            Station st = OffStation();
            var h = new Harness(st, "vault", Numbering(new List<Chunks>()));
            Op op = h.NewOp();
            h.Begin(op);
            BodyOf(h, op);
            Eq(StatusBytes(st), Vals(), "unread");
            Stream second = BodyOf(h, op);
            Eq(StatusBytes(st), Vals("501:0"), "the next request ends the first");
            ReadAll(second);
            ReadOnce(BodyOf(h, op));
            Eq(StatusBytes(st), Vals("501:0", "502:22"), "the second at its end");
            h.Done(op, "note", "load");
            Eq(StatusBytes(st), Vals("501:0", "502:22", "503:3"), "what was read, nothing ahead of it");
            List<Dictionary<string, object>> events = st.Events();
            Eq(Vals(events[events.Count - 2]["kind"], events[events.Count - 1]["kind"]), Vals("http", "op"),
                "the response's event goes before its operation's");
        });

        TestCase("bytes of a body disposed part-read are what was read", () =>
        {
            Station st = OffStation();
            var made = new List<Chunks>();
            var h = new Harness(st, "vault", Numbering(made));
            Op op = h.NewOp();
            h.Begin(op);
            Stream body = BodyOf(h, op);
            ReadOnce(body);
            body.Dispose();
            Eq(StatusBytes(st), Vals("501:1"), "at the disposal");
            Check(made[0].Closed, "the disposal reaches the body");
            h.Done(op, "note", "load");
            Eq(StatusBytes(st), Vals("501:1"), "once");
        });

        TestCase("close reports every body still unread, inside an operation or outside", () =>
        {
            Station st = OffStation();
            var h = new Harness(st, "vault", Numbering(new List<Chunks>()));
            Op op = h.NewOp();
            h.Begin(op);
            Stream first = BodyOf(h, null);
            Stream second = BodyOf(h, null);
            ReadOnce(first);
            Eq(StatusBytes(st), Vals(), "outside an operation, the next request ends nothing");
            ReadAll(second);
            BodyOf(h, op);
            Eq(StatusBytes(st), Vals("502:22"), "the second at its end");
            st.Close();
            List<object> want = Vals("502:22", "501:1", "503:0");
            Eq(StatusBytes(st), want, "what was read by then");
            ReadAll(first);
            h.Done(op, "note", "load");
            Eq(StatusBytes(st), want, "each once");
        });
    }

    /// <summary>Each part its own read; a whole read takes what is left.</summary>
    private sealed class Chunks : Stream
    {
        private readonly LinkedList<byte[]> parts = new LinkedList<byte[]>();
        public bool Closed;

        public Chunks(params string[] given)
        {
            foreach (string part in given)
            {
                parts.AddLast(Encoding.UTF8.GetBytes(part));
            }
        }

        public override bool CanRead => true;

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
            if (0 == count || 0 == parts.Count)
            {
                return 0;
            }
            byte[] head = parts.First.Value;
            parts.RemoveFirst();
            int got = Math.Min(count, head.Length);
            Array.Copy(head, 0, buffer, offset, got);
            if (got < head.Length)
            {
                parts.AddFirst(head.Skip(got).ToArray());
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
            Closed = true;
            base.Dispose(disposing);
        }
    }

    /// <summary>A body whose next part never comes: a read waits for its token, or the close.</summary>
    private sealed class Stalled : Stream
    {
        private readonly ManualResetEventSlim closed = new ManualResetEventSlim(false);

        public override bool CanRead => true;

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
            closed.Wait();
            return 0;
        }

        public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken token)
        {
            return Waited(token);
        }

        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken token = default)
        {
            return new ValueTask<int>(Waited(token));
        }

        private Task<int> Waited(CancellationToken token)
        {
            return Task.Run(() =>
            {
                closed.Wait(token);
                return 0;
            }, token);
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
            closed.Set();
            base.Dispose(disposing);
        }
    }

    private static Station.TransportFunc Answering(Func<int, Dictionary<string, object>> answer)
    {
        int seen = 0;
        return (fullurl, fetchdef) => answer(++seen);
    }

    // n x's then 10n y's, each part its own read.
    private static Station.TransportFunc Numbering(List<Chunks> made)
    {
        return Answering(n =>
        {
            var body = new Chunks(new string('x', n), new string('y', 10 * n));
            made.Add(body);
            return Map("status", 500 + n, "headers", Map(), "body", body);
        });
    }

    private static byte[] ReadAll(Stream body)
    {
        var out_ = new MemoryStream();
        var buf = new byte[64];
        for (int got = body.Read(buf, 0, 64); 0 < got; got = body.Read(buf, 0, 64))
        {
            out_.Write(buf, 0, got);
        }
        return out_.ToArray();
    }

    private static int ReadOnce(Stream body)
    {
        return body.Read(new byte[64], 0, 64);
    }

    private static List<object> StatusBytes(Station st)
    {
        return HttpEvents(st).Select(ev =>
        {
            Dictionary<string, object> http = HttpOf(ev);
            return (object)(Convert.ToString(http["status"], CultureInfo.InvariantCulture) + ":"
                + Convert.ToString(http["bytes"], CultureInfo.InvariantCulture));
        }).ToList();
    }

    private static Station OffStation()
    {
        var st = new Station(Map("proxy", "off", "config", Map("station", 1, "profiles",
            Map("default", Map("secrets", Map("providers", Vals(
                Map("kind", "memory", "values", Map("VAULT_APIKEY", "v")))))))));
        Cleanup(st.Close);
        return st;
    }

    private static Stream BodyOf(Harness h, Op op)
    {
        var res = (Dictionary<string, object>)h.Fetch("https://h/x", Map("method", "GET"), op);
        object body = res.GetValueOrDefault("body");
        Check(body is Stream, Shown(body));
        return (Stream)body;
    }
}

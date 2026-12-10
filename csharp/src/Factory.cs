// The factory table (design 6.2), a port of typescript/src/factory.ts: one
// build of an SDK per api, process wide. C# has no import by name for a
// package to self-register from, so Station.Provide is the whole bootstrap.

using System;
using System.Collections.Generic;

namespace Voxgig.Station
{
    /// <summary>An SDK's embedded config, and a constructor taking its options
    /// map, such as `opts => new SolarSDK(opts)`.</summary>
    public sealed class Factory
    {
        public readonly object Config;
        public readonly Func<Dictionary<string, object>, object> Construct;

        public Factory(object config, Func<Dictionary<string, object>, object> construct)
        {
            Config = config;
            Construct = construct;
        }
    }

    /// <summary>A registered api, with its descriptor normalized at Provide.</summary>
    public sealed class FactoryEntry
    {
        public readonly string Api;
        public readonly Factory Factory;
        public readonly Dictionary<string, object> Descriptor;
        public readonly List<string> Warnings;

        internal FactoryEntry(string api, Factory factory,
            Dictionary<string, object> descriptor, List<string> warnings)
        {
            Api = api;
            Factory = factory;
            Descriptor = descriptor;
            Warnings = warnings;
        }
    }

    internal static class FactoryTable
    {
        private static readonly Dictionary<string, FactoryEntry> Table =
            new Dictionary<string, FactoryEntry>();
        private static readonly object Gate = new object();

        // The same constructor and config again is a no-op, else a conflict.
        internal static FactoryEntry Provide(string api, Factory factory)
        {
            lock (Gate)
            {
                if (Table.TryGetValue(api, out FactoryEntry prior))
                {
                    if (Equals(prior.Factory.Construct, factory.Construct)
                        && ReferenceEquals(prior.Factory.Config, factory.Config))
                    {
                        return prior;
                    }
                    throw new StationError("station_factory_conflict",
                        "two different factories registered for api \"" + api + "\"; a process "
                        + "has one build of an SDK, and picking between two silently is not a "
                        + "thing to do quietly");
                }

                // No per-instance features: the entry is shared by every instance.
                Descriptor.Normalized normalized = Descriptor.NormalizeDescriptor(factory.Config, null);
                var entry = new FactoryEntry(api, factory, normalized.Descriptor, normalized.Warnings);
                Table[api] = entry;
                return entry;
            }
        }

        internal static FactoryEntry FactoryFor(string api)
        {
            lock (Gate)
            {
                return Table.TryGetValue(api, out FactoryEntry entry) ? entry : null;
            }
        }

        internal static List<string> Provided()
        {
            lock (Gate)
            {
                var apis = new List<string>(Table.Keys);
                apis.Sort(StringComparer.Ordinal);
                return apis;
            }
        }

        internal static void Reset()
        {
            lock (Gate)
            {
                Table.Clear();
            }
        }
    }
}

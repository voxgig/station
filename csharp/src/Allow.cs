// The allowlist, as station enforces it (station design 16, the `allow`
// corpus section): the keys a generated SDK checks against its own
// `allow.op`.
//
// A port of typescript/src/allow.ts, which is canonical.

using System.Collections;
using System.Collections.Generic;

namespace Voxgig.Station
{
    public static class Allow
    {
        private static readonly string[] Raw = { "direct", "graphql" };

        /// <summary>An operation as the allowlist reads it: no entity for raw access.</summary>
        public sealed class OpRef
        {
            public readonly string Entity;
            public readonly string Name;
            public readonly string Action;

            public OpRef(string entity, string name, string action)
            {
                Entity = entity;
                Name = name;
                Action = action;
            }

            /// <summary>An operation as the corpus spells it, or null.</summary>
            public static OpRef Of(object node)
            {
                if (!(node is IDictionary<string, object> map))
                {
                    return null;
                }
                object name = Descriptor.GetProp(map, "name");
                return new OpRef(Descriptor.GetProp(map, "entity") as string,
                    null == name ? "" : Attach.StringText(name),
                    Descriptor.GetProp(map, "action") as string);
            }
        }

        /// <summary>"ok", "station_op_allow" or "station_method_allow".</summary>
        public static string AllowCheck(object policy, OpRef op, string method)
        {
            if (!(policy is IDictionary<string, object> allow))
            {
                return "ok";
            }
            if (null != op && Descriptor.GetProp(allow, "op") is IList ops)
            {
                HashSet<string> admitted = Entries(ops);
                bool any = false;
                foreach (string key in OpKeys(op))
                {
                    if (admitted.Contains(key.ToUpperInvariant()))
                    {
                        any = true;
                        break;
                    }
                }
                if (!any)
                {
                    return "station_op_allow";
                }
            }
            if (null != method && Descriptor.GetProp(allow, "method") is IList methods
                && !Entries(methods).Contains(method.ToUpperInvariant()))
            {
                return "station_method_allow";
            }
            return "ok";
        }

        /// <summary>
        /// The keys an operation is admitted by, most specific first. Raw
        /// access is admitted by its own name alone.
        /// </summary>
        public static List<string> OpKeys(OpRef op)
        {
            var keys = new List<string>();
            if (null == op.Entity && null != op.Name && 0 <= System.Array.IndexOf(Raw, op.Name))
            {
                keys.Add(op.Name);
                return keys;
            }
            if (null != op.Entity)
            {
                string base_ = op.Entity + "." + op.Name;
                if (null != op.Action)
                {
                    keys.Add(base_ + ":" + op.Action);
                }
                keys.Add(base_);
            }
            keys.Add(op.Name);
            keys.Add("*");
            return keys;
        }

        /// <summary>
        /// The operation an SDK context names, if it names one: its fields as
        /// the generated feature reads them. An SDK names no entity as "" or,
        /// in older ones, "_", and an action rides the op's input as
        /// `$action`.
        /// </summary>
        public static OpRef OpOf(string entity, string name, string input,
            object reqdata, object reqmatch)
        {
            if (!Named(name))
            {
                return null;
            }
            object action = Descriptor.GetProp("data" == input ? reqdata : reqmatch, "$action");
            return new OpRef(Named(entity) ? entity : null, name,
                action is string text && 0 < text.Length ? text : null);
        }

        public static StationError AllowRefusal(string code, string plugin, OpRef op, string method)
        {
            return "station_op_allow" == code
                ? new StationError(code, "operation \"" + OpKeys(op)[0]
                    + "\" denied by the allow.op policy of plugin \"" + plugin + "\"")
                : new StationError(code, "method \"" + (method ?? "null").ToUpperInvariant()
                    + "\" denied by the allow.method policy of plugin \"" + plugin + "\"");
        }

        // Null where `op` is no list, which leaves nothing unchecked.
        internal static StationError UnnamedOpRefusal(object policy, string plugin)
        {
            if (!(policy is IDictionary<string, object> allow)
                || !(Descriptor.GetProp(allow, "op") is IList))
            {
                return null;
            }
            return new StationError("station_op_allow", "every operation denied: the allow.op "
                + "policy of plugin \"" + plugin + "\" cannot be checked, since its SDK was "
                + "generated before station 0.6.0 and names no operation; generate the SDK again");
        }

        private static HashSet<string> Entries(IList list)
        {
            var out_ = new HashSet<string>();
            foreach (object entry in list)
            {
                if (entry is string text)
                {
                    string key = text.Trim().ToUpperInvariant();
                    if (0 < key.Length)
                    {
                        out_.Add(key);
                    }
                }
            }
            return out_;
        }

        private static bool Named(string val)
        {
            return !string.IsNullOrEmpty(val) && "_" != val;
        }
    }
}

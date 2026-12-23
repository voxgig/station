package JAVAPACKAGE.feature;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import com.voxgig.station.Allow;
import com.voxgig.station.Station;
import com.voxgig.station.StationError;

import JAVAPACKAGE.core.Context;
import JAVAPACKAGE.core.Feature;
import JAVAPACKAGE.core.Result;
import JAVAPACKAGE.core.Utility;

// Binds this SDK to a voxgig/station control surface: registration,
// wire-truth http events, the allowlist, and placeholder credential
// injection. Thin by design - all logic it calls lives in the station
// library (station design 2); Station.featureBinding resolves the station
// from the feature options or the ambient instance, verifies wrap
// position, registers, and settles what construction took out of the
// options. It writes nothing into this SDK's options (station design 3.6).
// No station open -> null binding, and the feature is an inert no-op
// (station design 3.1).
//
// The one piece that must live here rather than in the library is the
// typed transport wrap: the library cannot see this SDK's generated
// FetcherFn type, so the wrap is installed here and delegates every
// request to Station.transport - the allowlist, policy, the placeholder,
// copy-on-inject, and the http event all happen there (station design
// 3.3, 5.3, 16).
@SuppressWarnings({"unchecked"})
public class StationFeature extends BaseFeature {

  private Station station;
  private String slug;

  public StationFeature() {
    super("station", "0.0.1", true);
  }

  @Override
  public void init(Context ctx, Map<String, Object> options) {
    Station st = Station.from(options);
    if (null == st) {
      return;
    }

    // Feature position in client.features IS init order; the library's
    // wrap-position guard reads it (station design 3.3).
    List<String> names = new ArrayList<>();
    for (Feature f : ctx.client.features) {
      names.add(f.getName());
    }

    Map<String, Object> binding = st.featureBinding(ctx.client, names,
        ctx.utility.fetcher, ctx.config, ctx.options, options);
    if (null == binding) {
      return;
    }

    this.station = st;
    this.slug = (String) binding.get("plugin");

    final Station stn = st;
    final String plug = this.slug;
    final Utility.FetcherFn inner = ctx.utility.fetcher;
    Utility.FetcherFn wrap = (fctx, fullurl, fetchdef) -> stn.transport(
        plug, fullurl, fetchdef,
        "live".equals(fctx.client.mode),
        corrOf(fctx),
        streams(fctx),
        opOf(fctx),
        (url, def) -> inner.fetch(fctx, url, def));
    stn.markTransport(wrap);
    ctx.utility.fetcher = wrap;
  }

  // Hook bridge (station design 3 item 3): operation semantics correlated
  // with the http events via a per-operation id on the SDK's own ctx. An
  // entity operation the allowlist refuses goes where the SDK's point
  // selection throws it, before any request (station design 16).

  @Override
  public void prePoint(Context ctx) {
    if (null == this.station) {
      return;
    }
    String corr = this.station.nextCorr();
    Map<String, Object> state = new LinkedHashMap<>();
    state.put("corr", corr);
    state.put("start", System.currentTimeMillis());
    ctx.out.put("station$", state);
    StationError refused = this.station.refused(this.slug, opOf(ctx), corr);
    if (null != refused) {
      ctx.out.put("point", refused);
    }
  }

  @Override
  public void preDone(Context ctx) {
    if (null == this.station) {
      return;
    }
    this.station.opEvent(this.slug, corrOf(ctx), startOf(ctx),
        opEntity(ctx), opName(ctx), outcome(ctx));
  }

  @Override
  public void preUnexpected(Context ctx) {
    if (null == this.station) {
      return;
    }
    this.station.opEvent(this.slug, corrOf(ctx), startOf(ctx),
        opEntity(ctx), opName(ctx), "unexpected");
  }

  private static String corrOf(Context ctx) {
    Object state = ctx.out.get("station$");
    if (state instanceof Map) {
      Object corr = ((Map<String, Object>) state).get("corr");
      if (corr instanceof String) {
        return (String) corr;
      }
    }
    return null;
  }

  // A raw response's body is read as a stream, so one relayed by the proxy is too.
  private static boolean streams(Context ctx) {
    Object response = null == ctx.point ? null : ctx.point.get("response");
    return response instanceof Map
        && "raw".equals(((Map<String, Object>) response).get("kind"));
  }

  // An SDK names no entity as "_", and a custom action rides the op's input.
  private static Allow.OpRef opOf(Context ctx) {
    if (null == ctx || null == ctx.op) {
      return null;
    }
    return Allow.opOf(ctx.op.entity, ctx.op.name, ctx.op.input, ctx.reqdata, ctx.reqmatch);
  }

  private static Long startOf(Context ctx) {
    Object state = ctx.out.get("station$");
    if (state instanceof Map) {
      Object start = ((Map<String, Object>) state).get("start");
      if (start instanceof Long) {
        return (Long) start;
      }
    }
    return null;
  }

  private static String opEntity(Context ctx) {
    if (null != ctx.op) {
      return ctx.op.entity;
    }
    return null == ctx.entity ? "" : ctx.entity.getName();
  }

  private static String opName(Context ctx) {
    return null == ctx.op ? "" : ctx.op.name;
  }

  private static String outcome(Context ctx) {
    Result result = ctx.result;
    if (null == result) {
      return "unknown";
    }
    if (null != result.err) {
      return "err";
    }
    if (!result.ok) {
      return "err";
    }
    return "ok";
  }
}

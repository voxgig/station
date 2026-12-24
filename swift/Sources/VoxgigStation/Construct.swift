// What station hands an SDK's constructor (station design 3.6, the
// `construct` corpus section). Nothing is written into an SDK's options
// after this.
//
// A port of typescript/src/construct.ts, which is canonical. The options
// are station's native map in Station.options() and the SDK's own Value
// map in the generated adapter's stationOptions(), so the step is a plan
// that each applies to its own map.

import Foundation

/// Where the transport wrap puts the placeholder the SDK did not:
/// `location` is header, query or cookie.
public struct Place: Equatable {
  public let location: String
  public let name: String
  public let prefix: String

  public init(_ location: String, _ name: String, _ prefix: String) {
    self.location = location
    self.name = name
    self.prefix = prefix
  }

  public var json: Json {
    return .map(["in": .str(location), "name": .str(name), "prefix": .str(prefix)])
  }
}

/// The construction step for one set of options. Dotted names are paths.
public struct ConstructPlan {
  /// The credential options taken out of the options.
  public let take: [String]
  /// What the station entry's calleropts leaves out.
  public let caller: [String]
  /// The options that get the placeholder, so the SDK places it itself.
  public let place: [String]
  public let placeholder: String
  let named: Bool
}

/// What construction took out, until the registration that names the
/// instance settles it (design 3.6). It rides the station entry in place
/// of the Station, which it carries.
public final class Construction {
  public let station: Station
  let taken: [String: Json]
  let named: Bool

  init(station: Station, taken: [String: Json], named: Bool) {
    self.station = station
    self.taken = taken
    self.named = named
  }
}

public enum Construct {

  /// The names any sdkgen SDK has used for a credential option.
  public static let credentialOptions = ["apikey", "token", "username", "password", "secret"]

  /// The options an active auth's credential lists, in position order.
  public static func ids(_ auth: Json) -> [String] {
    guard true == auth.get("active").asBool else {
      return []
    }
    return (auth.get("credential").asList ?? []).compactMap { $0.get("option").asStr }
  }

  /// Auth is switched off where the options' `auth` is null or not active.
  public static func switchedOff(_ opts: Json) -> Bool {
    guard opts.isMap, opts.has("auth") else {
      return false
    }
    let auth = opts.get("auth")
    return auth.isNull || (auth.isMap && false == auth.get("active").asBool)
  }

  public static func plan(
    _ auth: Json, _ known: Bool, _ switched: Bool, _ placeholder: String
  ) -> ConstructPlan {
    return plan(auth, known, switched, placeholder, named: false)
  }

  static func plan(
    _ auth: Json, _ known: Bool, _ switched: Bool, _ placeholder: String, named: Bool
  ) -> ConstructPlan {
    let ids = Construct.ids(auth)
    let kind = auth.get("kind").asStr
    var take = credentialOptions
    if known {
      take = Array(Set(credentialOptions + ids)).sorted(by: Descriptor.utf8Less)
        .filter { !("hmac" == kind && ids.contains($0)) }
    }
    let placed =
      known && true == auth.get("active").asBool && !switched
      && ("apikey" == kind || "bearer" == kind)
    return ConstructPlan(
      take: take,
      caller: credentialOptions + ["key"] + (known ? ids : []),
      place: placed ? ids : [],
      placeholder: placeholder,
      named: named)
  }

  /// The plan applied to station's native options: the options the SDK is
  /// constructed with, the calleropts, and every value taken out.
  public static func apply(_ plan: ConstructPlan, _ opts: [String: Any?]) -> (
    options: [String: Any?], calleropts: [String: Any?], taken: [String: Json]
  ) {
    var options = opts
    var taken: [String: Json] = [:]
    for name in plan.take {
      let out = takeOut(options, path(name))
      if out.had {
        options = out.map
        taken[name] = Station.jsonOf(out.value)
      }
    }
    var calleropts = options
    for name in plan.caller {
      calleropts = takeOut(calleropts, path(name)).map
    }
    for id in plan.place {
      options = putIn(options, path(id), plan.placeholder)
    }
    return (options, calleropts, taken)
  }

  public static func rungOf(_ auth: Json, _ switched: Bool, _ resolve: String?) -> String {
    if true != auth.get("active").asBool || "hmac" == auth.get("kind").asStr || switched {
      return "none"
    }
    return "proxy" == resolve ? "R2" : "R1"
  }

  /// What became of the values construction took out, once the instance's
  /// auth is known, and which credential options the SDK still holds.
  public static func classify(
    _ auth: Json, _ taken: [String: Json], _ options: Json, _ placeholder: String, _ rung: String
  ) -> (hoisted: [String: String], dropped: [String], kept: [String]) {
    let ids = Construct.ids(auth)
    var hoisted: [String: String] = [:]
    var dropped: [String] = []
    for name in taken.keys.sorted(by: Descriptor.utf8Less) {
      guard let value = taken[name]?.asStr, !value.isEmpty, placeholder != value else {
        continue
      }
      if "none" != rung && ids.contains(name) {
        hoisted[name] = value
      } else {
        dropped.append(name)
      }
    }
    let kept = ids.filter { id in
      guard let value = optionValue(options, id).asStr else {
        return false
      }
      return !value.isEmpty && placeholder != value
    }.sorted(by: Descriptor.utf8Less)
    return (hoisted, dropped, kept)
  }

  public static func placeOf(_ auth: Json, _ opts: Json, _ rung: String) -> Place? {
    if "none" == rung || auth.isNull {
      return nil
    }
    let own = opts.get("auth")
    let given = (auth.get("in").asStr ?? "header").lowercased()
    let location = "query" == given || "cookie" == given ? given : "header"
    let name = own.text("name") ?? auth.text("name") ?? "Authorization"
    return Place(
      location, "header" == location ? name.lowercased() : name,
      own.get("prefix").asStr ?? auth.get("prefix").asStr ?? "")
  }

  /// The whole construction step, as the corpus states it.
  public static func construct(_ spec: Json, _ placeholder: String) -> Json {
    let auth = spec.get("auth")
    let opts = spec.get("opts")
    let switched = switchedOff(opts)
    let applied = apply(
      plan(auth, true == spec.get("known").asBool, switched, placeholder),
      (Station.native(opts) as? [String: Any?]) ?? [:])
    let options = Station.jsonOf(applied.options)
    let rung = rungOf(auth, switched, spec.get("resolve").asStr)
    let (hoisted, dropped, kept) = classify(auth, applied.taken, options, placeholder, rung)
    return .map([
      "calleropts": Station.jsonOf(applied.calleropts),
      "dropped": .list(dropped.map { .str($0) }),
      "hoisted": .map(hoisted.mapValues { .str($0) }),
      "kept": .list(kept.map { .str($0) }),
      "options": options,
      "place": placeOf(auth, options, rung)?.json ?? .bool(false),
      "rung": .str(rung),
    ])
  }

  public static func optionValue(_ options: Json, _ id: String) -> Json {
    var at = options
    for key in path(id) {
      guard at.has(key) else {
        return .null
      }
      at = at.get(key)
    }
    return at
  }

  static func path(_ name: String) -> [String] {
    return name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
  }

  static func takeOut(_ map: [String: Any?], _ keys: [String]) -> (
    map: [String: Any?], had: Bool, value: Any?
  ) {
    guard let key = keys.first, let at = map.index(forKey: key) else {
      return (map, false, nil)
    }
    var out = map
    if 1 == keys.count {
      out.removeValue(forKey: key)
      return (out, true, map[at].value)
    }
    guard let inner = map[at].value as? [String: Any?] else {
      return (map, false, nil)
    }
    let taken = takeOut(inner, Array(keys.dropFirst()))
    if !taken.had {
      return (map, false, nil)
    }
    if taken.map.isEmpty {
      out.removeValue(forKey: key)
    } else {
      out.updateValue(taken.map, forKey: key)
    }
    return (out, true, taken.value)
  }

  static func putIn(_ map: [String: Any?], _ keys: [String], _ value: Any?) -> [String: Any?] {
    var out = map
    let key = keys[0]
    if 1 == keys.count {
      out.updateValue(value, forKey: key)
    } else {
      let inner = (map[key] ?? nil) as? [String: Any?] ?? [:]
      out.updateValue(putIn(inner, Array(keys.dropFirst()), value), forKey: key)
    }
    return out
  }
}

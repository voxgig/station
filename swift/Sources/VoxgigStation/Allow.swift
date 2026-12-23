// The allowlist, as station enforces it (station design 16, the `allow`
// corpus section): the keys a generated SDK checks against its own
// `allow.op`.
//
// A port of typescript/src/allow.ts, which is canonical.

import Foundation

/// The operation a request belongs to: an entity operation, or raw access
/// (`direct`, `graphql`) with no entity.
public struct OpRef: Equatable {
  public let entity: String?
  public let name: String
  public let action: String?

  public init(entity: String? = nil, name: String, action: String? = nil) {
    self.entity = entity
    self.name = name
    self.action = action
  }

  /// The operation an SDK context names, if it names one. An SDK names no
  /// entity, or no operation, as '' or, in older ones, '_'.
  public static func of(entity: String?, name: String?, action: String?) -> OpRef? {
    guard let name = name, named(name) else {
      return nil
    }
    return OpRef(
      entity: named(entity) ? entity : nil, name: name,
      action: (action ?? "").isEmpty ? nil : action)
  }

  static func named(_ text: String?) -> Bool {
    guard let text = text else {
      return false
    }
    return !text.isEmpty && "_" != text
  }
}

public enum Allow {

  static let raw: Set<String> = ["direct", "graphql"]

  /// `ok`, or the code of the refusal: the operation first, then the method.
  public static func check(_ policy: Json, _ op: OpRef?, _ method: String?) -> String {
    guard policy.isMap else {
      return "ok"
    }
    if let op = op, let list = policy.get("op").asList {
      let admitted = entries(list)
      if !opKeys(op).contains(where: { admitted.contains($0.uppercased()) }) {
        return "station_op_allow"
      }
    }
    if let method = method, let list = policy.get("method").asList {
      if !entries(list).contains(method.uppercased()) {
        return "station_method_allow"
      }
    }
    return "ok"
  }

  /// The keys an operation is admitted by, most specific first. Raw
  /// access is admitted by its own name alone.
  public static func opKeys(_ op: OpRef) -> [String] {
    if nil == op.entity && raw.contains(op.name) {
      return [op.name]
    }
    var keys: [String] = []
    if let entity = op.entity {
      let base = entity + "." + op.name
      if let action = op.action {
        keys.append(base + ":" + action)
      }
      keys.append(base)
    }
    return keys + [op.name, "*"]
  }

  public static func refusal(
    _ code: String, _ plugin: String, _ op: OpRef?, _ method: String?
  ) -> StationError {
    if "station_op_allow" == code, let op = op {
      return StationError(
        code,
        "operation \"" + opKeys(op)[0] + "\" denied by the allow.op policy of plugin \""
          + plugin + "\"")
    }
    return StationError(
      code,
      "method \"" + (method ?? "").uppercased() + "\" denied by the allow.method policy of plugin \""
        + plugin + "\"")
  }

  static func entries(_ list: [Json]) -> Set<String> {
    var out = Set<String>()
    for entry in list {
      guard let text = entry.asStr else {
        continue
      }
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
      if !trimmed.isEmpty {
        out.insert(trimmed)
      }
    }
    return out
  }
}

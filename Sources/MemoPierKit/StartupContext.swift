import Foundation

extension MemoryConnection {
  /// Owner previews project exactly the same capacity cut as initialize. The
  /// actor is explicit because the owner's connection itself has no other host.
  func startupPreviewResponse(_ response: MemoryResponse, request: MemoryRequest) throws -> MemoryResponse {
    guard request.operation == "startup.preview", response.ok, var value = response.result?.object,
      let projectID else { return response }
    let asActor = request.parameters["as"]?.string ?? "codex"
    guard request.parameters["as"] == nil || request.parameters["as"]?.string != nil,
      AgentHost.identifiers.contains(asActor) else { throw MemoryAPIError("invalid_request", "Choose codex, claude-code or antigravity for the startup preview") }
    let preview = MemoryConnection(locations: locations, path: path, actor: asActor, readOnly: readOnly, project: projectID, profile: .agent, manager: manager)
    try preview.bind()
    let line = preview.pickupLine()
    let prefix = (line.map { $0.text + "\n\n" } ?? "") + AgentSurface.instructions(readOnly: readOnly) + preview.includeInstructions()
    let digest = preview.boundedDigest(value["text"]?.string ?? "", otherUnits: prefix.utf16.count).trimmingCharacters(in: .newlines)
    let original = value["refs"]?.array?.compactMap(\.string) ?? []
    let lines = digest.components(separatedBy: "\n")
    let kept = original.filter { ref in lines.contains { $0.hasPrefix("- ") && ($0.contains("[" + ref + " ·") || $0.hasSuffix("[" + ref + "]")) } }
    let removed = original.filter { !kept.contains($0) }
    value["omitted"] = .array((value["omitted"]?.array ?? []) + removed.map { .object(["ref": .string($0), "reason": .string("capacity")]) })
    value["text"] = .string(digest)
    value["refs"] = .array(kept.map(MemoryJSON.string))
    value["lines_used"] = .number(Double(kept.count))
    value["units_used"] = .number(Double(digest.utf16.count))
    value["pickup_line"] = line.map { .string($0.text) } ?? .null
    value["instructions"] = .string(prefix + (digest.isEmpty ? "" : "\n\n" + digest))
    var result = response; result.result = .object(value)
    return result
  }
}

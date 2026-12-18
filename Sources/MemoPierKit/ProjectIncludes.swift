import Foundation
import MemoPierWire

extension ProjectManager {
  public func setIncludes(_ id: String, members: [String], names: [String: String]? = nil) throws -> ManagedProject {
    try locked {
      var registry = try load()
      guard let i = registry.projects.firstIndex(where: { $0.id == id }), members.count <= 8,
        Set(members).count == members.count, !members.contains(id),
        members.allSatisfy({ member in registry.projects.contains { $0.id == member } }) else {
        throw MemoryAPIError("invalid_request", "Choose up to eight different registered member projects")
      }
      var proposed = registry.projects[i]
      proposed.includes = members
      proposed.includeNames = (names ?? proposed.includeNames ?? [:]).filter { members.contains($0.key) }.mapValues(\.precomposedStringWithCanonicalMapping)
      if let names, !Set(names.keys).isSubset(of: Set(members)) { throw MemoryAPIError("invalid_request", ProjectIncludeNames.validationMessage) }
      _ = try ProjectIncludeNames.resolve(proposed, projects: registry.projects)
      if members != registry.projects[i].includes ?? [] || proposed.includeNames != (registry.projects[i].includeNames ?? [:]) {
        registry.projects[i].includes = members; registry.projects[i].includeNames = proposed.includeNames; registry.projects[i].generation += 1
        try save(registry)
      }
      return registry.projects[i]
    }
  }

  public func include(_ id: String, member: String, remove: Bool = false, name: String? = nil) throws -> ManagedProject {
    try locked {
      var registry = try load()
      guard let i = registry.projects.firstIndex(where: { $0.id == id }), id != member,
        registry.projects.contains(where: { $0.id == member }) else {
        throw MemoryAPIError("invalid_request", "Choose a different registered project")
      }
      var members = registry.projects[i].includes ?? []
      if remove { members.removeAll { $0 == member } }
      else if !members.contains(member) { members.append(member) }
      guard members.count <= 8 else { throw MemoryAPIError("invalid_request", "A project can include at most eight members") }
      var proposed = registry.projects[i]
      proposed.includes = members
      var names = (proposed.includeNames ?? [:]).filter { members.contains($0.key) }
      if let name { guard !remove else { throw MemoryAPIError("invalid_request", "Use a name only when including a member") }; names[member] = name.precomposedStringWithCanonicalMapping }
      proposed.includeNames = names
      _ = try ProjectIncludeNames.resolve(proposed, projects: registry.projects)
      if members != registry.projects[i].includes ?? [] || names != registry.projects[i].includeNames ?? [:] {
        registry.projects[i].includes = members
        registry.projects[i].includeNames = names
        registry.projects[i].generation += 1
        try save(registry)
      }
      return registry.projects[i]
    }
  }
  func includeStatus(_ project: ManagedProject, in registry: ProjectRegistry) throws -> MemoryJSON {
    let names = try ProjectIncludeNames.resolve(project, projects: registry.projects)
    return .array((project.includes ?? []).map { id in
      let member = registry.projects.first { $0.id == id }
      return .object(["id": .string(id), "name": names[id].map(MemoryJSON.string) ?? .null,
        "root": member.map { .string($0.root) } ?? .null,
        "readable": .bool(member.map { $0.enabled && (try? validate($0, path: $0.root)) != nil } ?? false)])
    })
  }
}

/// The dashboard needs the size of the largest ordinary startup and the tools'
/// public descriptions. The returned projection contains only these estimates.
public struct ProjectContextForecast: Sendable {
  public let tokens: Int
  public let bytes: Int
  public let units: Int
  public let tools: [MemoryJSON]?
}

extension ProjectManager {
  public func contextForecast(project: String, path: String, countTokens: (String) -> Int) throws -> ProjectContextForecast? {
    let registry = try locked { try load() }
    guard registry.projects.contains(where: { $0.id == project && $0.enabled }) else { return nil }
    let snapshot = ProjectManager(locations: locations, forecast: registry)
    let contents = try snapshot.locked { () -> (String, [MemoryJSON]?)? in
      var longest: String?, tools: [MemoryJSON]?
      for actor in AgentHost.identifiers {
        let connection = MemoryConnection(locations: locations, path: path, actor: actor, project: project,
                                          profile: .agent, manager: snapshot)
        if tools == nil { tools = (try? connection.agentToolDefinitions())?.array }
        if let text = try? connection.startupText(), text.utf16.count > (longest?.utf16.count ?? -1) {
          longest = text
        }
      }
      guard let longest else { return nil }
      return (longest, tools)
    }
    // Discard the entire estimate if policy changed while the stores were read.
    let original = try Wire.encode(registry)
    guard let (text, tools) = contents, try locked({ try Wire.encode(load()) == original }) else { return nil }
    return ProjectContextForecast(tokens: countTokens(text), bytes: text.utf8.count, units: text.utf16.count, tools: tools)
  }
}

struct IncludedStore {
  var project: ManagedProject
  var name: String
  var order: Int
  var service: MemoryService
}

extension MemoryConnection {
  func namedProjects(validate: Bool) throws -> [(ManagedProject, String)] {
    let registry = try manager.load()
    guard let id = projectID, let own = registry.projects.first(where: { $0.id == id }) else { return [] }
    let names = try ProjectIncludeNames.resolve(own, projects: registry.projects)
    var result = [(own, names[own.id]!)]
    for id in own.includes ?? [] {
      guard let member = registry.projects.first(where: { $0.id == id }), member.id != own.id else { continue }
      let label = names[member.id]!
      if member.enabled && (!validate || (try? manager.validateForAccess(member, path: member.root)) != nil) { result.append((member, label)) }
    }
    return result
  }
  func memberIDs() -> [String] { (try? namedProjects(validate: true).dropFirst().map { $0.0.id }) ?? [] }
  func includeInstructions() -> String {
    guard profile == .agent, let projects = try? namedProjects(validate: true), projects.count > 1 else { return "" }
    return " This folder also reads memory from: " + projects.dropFirst().map(\.1).joined(separator: ", ")
      + ". Results name their project; pass project to remember when a conclusion belongs to one of them."
  }
  func toolDefinitions() -> MemoryJSON {
    guard profile == .agent else { return MemoryContracts.tools(readOnly: readOnly, profile: profile) }
    if unbound {
      return workNotesAvailable() ? .array(AgentSurface.definitions(readOnly: true, pickup: true).array!.filter { $0["name"] == .string("pickup") }) : .array([])
    }
    prepareStoreLanguage()
    let projects = (try? namedProjects(validate: true).map(\.1)) ?? []
    return AgentSurface.definitions(readOnly: readOnly, projects: projects.count > 1 ? projects : [], pickup: workNotesAvailable(), queryDescription: storeLanguage?.queryDescription ?? "Keywords.")
  }
  /// Configured, project-specific definitions for owner forecasts; no delivery event.
  public func agentToolDefinitions() throws -> MemoryJSON { try withPolicy { toolDefinitions() } }
  /// Acquire store locks in stable project-id order and retain every access gate until
  /// output/audit completes. A member's authorization is re-read on every frame.
  func withStores<T>(writing: Bool = false, ownWriting: Bool = false, notesOnly: Bool = false, _ body: ([IncludedStore], [String]) throws -> T) throws -> T {
    let named = try namedProjects(validate: false)
    let indexed = named.enumerated().filter { !notesOnly || $0.element.0.workNotes == true }.map { (order: $0.offset, project: $0.element.0, name: $0.element.1) }.sorted { $0.project.id < $1.project.id }
    return try manager.withDeadline(manager.remainingWait) {
      func acquire(_ index: Int, _ stores: [IncludedStore], _ busy: [String]) throws -> T {
        if index == indexed.count { return try body(stores.sorted { $0.order < $1.order }, busy) }
        let item = indexed[index]
        let own = item.project.id == projectID
        let access = own ? managedAccess! : ManagedAccess(manager: manager, project: item.project.id, path: item.project.root, generation: item.project.generation)
        // Do not catch body failures as if they were a member's open failure.
        var opened: IncludedStore?
        var openError: Error?
        var entered = false
        do { return try access.withAccess {
          entered = true
          do {
            let store = try Store(Locations(home: locations.home, data: URL(fileURLWithPath: item.project.store)), access: access, lockWait: manager.remainingWait, sharedRead: !writing && !(own && ownWriting))
            let service = try MemoryService(store: store, workspace: item.project.id, actor: actor, readOnly: readOnly, path: own ? path : item.project.root)
            service.instanceID = instanceID; service.ranker = ranker; service.tokenizer = tokenizer
            service.auditSurface = auditSurface
            service.startupName = item.name
            service.textDelivery = profile == .agent
            opened = IncludedStore(project: item.project, name: item.name, order: item.order, service: service)
          } catch { openError = error }
          if let opened { return try acquire(index + 1, stores + [opened], busy) }
          if own { throw openError ?? MemoryAPIError("storage_unavailable", "Own memory store unavailable") }
          let retryable = openError.map { MemoryAPIError.wrapping($0).retryable } ?? false
          return try acquire(index + 1, stores, retryable ? busy + [item.name] : busy)
        } } catch {
          if own || entered { throw error }
          return try acquire(index + 1, stores, MemoryAPIError.wrapping(error).retryable ? busy + [item.name] : busy)
        }
      }
      return try acquire(0, [], [])
    }
  }
  func includedDigest(name: String, mentionRecall: Bool = true) throws -> String? {
    try withStores { stores, _ in
      let items = try stores.flatMap { entry in
        try entry.service.startupCandidates(bounded: true).map { item -> MemoryJSON in
          var value = item.object!
          if entry.order != 0 { value["project"] = .string(entry.name) }
          return .object(value)
        }
      }
      let text = StartupDigest.select(items, name: name, mentionRecall: mentionRecall)["text"]?.string ?? ""
      return text.isEmpty ? nil : text
    }
  }
  func executeIncludedOwner(_ request: MemoryRequest) throws -> MemoryResponse {
    guard actor == MemoryService.userActor else { throw MemoryAPIError("authorization_failed", "Only the owner can review startup memory") }
    return try withStores(writing: request.operation == "review.apply", ownWriting: request.operation == "review.queue") { stores, _ in
      guard let own = stores.first(where: { $0.order == 0 }) else { throw MemoryAPIError("storage_unavailable", "Own memory unavailable") }
      own.service.startupProjection = { pending in
        func candidates(bounded: Bool) throws -> [MemoryJSON] {
          try stores.flatMap { entry in
            try entry.service.startupCandidates(pending: pending, bounded: bounded).map { value in
              var item = value.object!
              if entry.order != 0 { item["project"] = .string(entry.name) }
              return MemoryJSON.object(item)
            }
          }
        }
        return StartupDigest.preview(selected: try candidates(bounded: true), all: try candidates(bounded: false), name: own.name)
      }
      defer { own.service.startupProjection = nil }
      return own.service.execute(request)
    }
  }
  func executeIncluded(_ original: MemoryRequest) throws -> MemoryResponse {
    try withStores(writing: original.operation == "remember") { stores, busy in
      guard let own = stores.first(where: { $0.order == 0 }) else { throw MemoryAPIError("storage_unavailable", "Own memory unavailable") }
      let started = DispatchTime.now().uptimeNanoseconds
      let service = own.service
      service.storeLanguage = storeLanguage ?? .unknown
      service.operationStarted = started
      service.deliverySuffix = busy.map { "\n(\($0) was busy and is not included.)" }.joined()
      service.recallStores = stores.count
      func locate(_ reference: MemoryReference) throws -> IncludedStore {
        for entry in stores {
          do {
            if reference.kind == "source" { _ = try entry.service.source(reference) }
            else { _ = try entry.service.exact(reference) }
            return entry
          } catch let error as MemoryAPIError where error.code == "not_found" { continue }
        }
        throw MemoryAPIError("not_found", "Reference not found in this project's readable stores")
      }
      var request = original
      var target = own
      if request.operation == "remember" {
        if let selection = request.parameters.removeValue(forKey: "project") {
          guard let name = selection.string, let found = stores.first(where: { $0.name == name }) else { throw MemoryAPIError("invalid_request", "Project is not currently readable") }
          target = found
        }
        if let replaces = request.parameters["replaces"]?.string {
          let found = try locate(AgentSurface.parse(replaces))
          if original.parameters["project"] != nil && found.project.id != target.project.id { throw MemoryAPIError("invalid_request", "project disagrees with replaces") }
          target = found
        }
        var translated = try AgentSurface.translate(request)
        if let id = translated.parameters["id"]?.string, let version = translated.parameters["expected_version"]?.number {
          let old = try target.service.exact(MemoryReference(id: id, version: Int(version)))
          if translated.parameters["publish"] == .bool(false) && old.status == "active" { throw MemoryAPIError("invalid_transition", "A published memory cannot become a draft") }
          if translated.parameters["applicability"] == nil { translated.parameters["applicability"] = try .value(old.applicability ?? MemoryApplicability()) }
          if translated.parameters["content"] == nil { translated.parameters["content"] = .string(old.detail) }
          translated.parameters["evidence"] = try .value(Array((old.evidence ?? []).suffix(31)))
        }
        if target.order != 0 { target.service.viaProject = own.project.id }
        let result = target.service.execute(translated)
        guard result.ok, let value = result.result else { return errorResponse(result.error ?? MemoryAPIError("storage_error", "No result")) }
        tokenizer = target.service.tokenizer
        return MemoryResponse(replayed: result.replayed, workspace: own.project.id, ok: true,
          result: .object(["text": .string(AgentSurface.remember(value, replayed: result.replayed == true))]))
      }
      let translated = try AgentSurface.translate(request)
      let p = try MemoryParameters(translated.parameters, allowed: Set(translated.parameters.keys))
      var candidates: [MemoryJSON] = []
      if request.operation == "recall" {
        // A store whose candidate window overflowed has further matches; one project alone says so.
        var more = false
        for entry in stores {
          entry.service.collectsDeliveryCandidates = true
          let response = entry.service.execute(translated)
          guard response.ok else { throw response.error ?? MemoryAPIError("storage_error", "Recall failed") }
          if response.result?["more_candidates"] == .bool(true) { more = true }
          for item in response.result?["items"]?.array ?? [] {
            var value = item.object!
            value["_store_order"] = .number(Double(entry.order))
            if entry.order != 0 { value["project"] = .string(entry.name) }
            let ref = AgentSurface.format(item["ref"])
            service.resultProjects[ref] = entry.project.id
            candidates.append(.object(value))
          }
        }
        candidates.sort {
          for flag in (ranker == "lex1" ? ["_all_terms"] : ["strong", "_all_terms"]) {
            if $0[flag]?.bool != $1[flag]?.bool { return $0[flag] == .bool(true) }
          }
          let a = $0["_bm25"]?.number ?? 0, b = $1["_bm25"]?.number ?? 0
          if a != b { return a < b }
          let ao = $0["_store_order"]?.number ?? 0, bo = $1["_store_order"]?.number ?? 0
          if ao != bo { return ao < bo }
          return AgentSurface.format($0["ref"]) < AgentSurface.format($1["ref"])
        }
        let result = try service.delivered(candidates, p: p, windowExhausted: more)
        let returned = Set(result["returned"]?.array?.compactMap(\.string) ?? [])
        for entry in stores where entry.order != 0 {
          let refs = candidates.filter { $0["_store_order"] == .number(Double(entry.order)) }.map { AgentSurface.format($0["ref"]) }.filter(returned.contains)
          if !refs.isEmpty { try entry.service.audit("read.recall.included", detail: .object(["via": .string(own.project.id), "returned": .array(refs.map(MemoryJSON.string))])) }
        }
        tokenizer = service.tokenizer
        return MemoryResponse(workspace: own.project.id, ok: true, result: .object(["text": result["text"] ?? .string("")]))
      }
      let refs = try p.references("refs", required: true, max: 16)
      guard !refs.isEmpty else {
        throw MemoryAPIError("invalid_request", "Select at least one exact reference")
      }
      for ref in refs {
        let entry = try locate(ref)
        entry.service.collectsDeliveryCandidates = true
        let input = MemoryRequest(operation: "expand", parameters: ["refs": try .value([ref])])
        let response = entry.service.execute(input)
        guard response.ok else { throw response.error ?? MemoryAPIError("storage_error", "Expand failed") }
        for item in response.result?["items"]?.array ?? [] {
          var value = item.object!
          if entry.order != 0 { value["project"] = .string(entry.name) }
          candidates.append(.object(value))
        }
      }
      let result = try service.delivered(candidates, p: p, defaultTokens: 1600, requested: refs.count)
      try service.audit("read.expand", detail: .object(["refs": .array(refs.map { .string(AgentSurface.format($0)) }),
        "found": .number(Double(result["returned"]?.array?.count ?? 0)), "ms": .number(service.elapsedMilliseconds)]))
      tokenizer = service.tokenizer
      return MemoryResponse(workspace: own.project.id, ok: true, result: .object(["text": result["text"] ?? .string("")]))
    }
  }
}

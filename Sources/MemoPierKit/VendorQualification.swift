import Foundation
import MemoPierWire

struct VendorFeatures: Codable {
  var stage: String
  var enabled: Bool
}
struct VendorSnapshot: Codable {
  var checkedAt: Double
  var versions: [String: String]
  var features: [String: VendorFeatures]
  var memoPierVersion: String? = BuildInfo.version
}
struct VendorTestResult: Decodable {
  var vendor: String
  var version: String?
  var passed: Bool
  var failed: [String]
  var hook_sha256: String?
  var runtime_source_hash: String?
  var measured_at: Double?
}

enum VendorQualification {
  static func version(_ raw: String) -> String? {
    raw.range(of: #"\b\d+\.\d+\.\d+(?:[-.][a-zA-Z0-9]+)*\b"#, options: .regularExpression).map {
      String(raw[$0])
    }
  }
  static func executable(_ vendor: String) -> URL? {
    guard let result = try? Run.command("/usr/bin/which", [vendor]), result.status == 0,
      result.output.hasPrefix("/")
    else { return nil }
    return URL(fileURLWithPath: result.output).resolvingSymlinksInPath()
  }
  static func detect(_ locations: Locations) throws -> VendorSnapshot {
    let temporary = IO.temporaryDirectory.appendingPathComponent(
      "memopier-versions-\(UUID().uuidString)")
    try IO.mkdir(temporary.appendingPathComponent(".codex"))
    try IO.mkdir(temporary.appendingPathComponent(".claude"))
    try IO.mkdir(temporary.appendingPathComponent("tmp"))
    defer { try? FileManager.default.removeItem(at: temporary) }
    let inherited = ProcessInfo.processInfo.environment
    var environment = Dictionary(
      uniqueKeysWithValues: ["PATH", "USER", "LOGNAME", "LANG", "SHELL"].compactMap { key in
        inherited[key].map { (key, $0) }
      })
    environment.merge([
      "HOME": temporary.path, "CODEX_HOME": temporary.appendingPathComponent(".codex").path,
      "CLAUDE_CONFIG_DIR": temporary.appendingPathComponent(".claude").path,
      "TMPDIR": temporary.appendingPathComponent("tmp").path,
      "XDG_CONFIG_HOME": temporary.appendingPathComponent(".config").path,
      "DISABLE_AUTOUPDATER": "1", "DISABLE_TELEMETRY": "1",
      "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
    ]) { _, new in new }
    var versions: [String: String] = [:]
    for vendor in ["claude", "codex"] {
      guard let executable = executable(vendor) else { continue }
      if vendor == "codex" {
        var folder = executable.deletingLastPathComponent()
        for _ in 0..<5 {
          if let raw = try? IO.read(folder.appendingPathComponent("package.json")),
            let package = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
            package["name"] as? String == "@openai/codex", let v = package["version"] as? String
          {
            versions[vendor] = v
            break
          }
          folder.deleteLastPathComponent()
        }
      }
      if versions[vendor] == nil {
        let output = try? Run.command(
          executable.path, ["--version"], timeout: 10, environment: environment)
        versions[vendor] = output?.status == 0 ? (version(output!.output) ?? "unknown") : "unknown"
      }
    }
    var features: [String: VendorFeatures] = [:]
    if let executable = executable("codex") {
      // Only feature overrides enter the isolated home. Credentials, hooks,
      // project trust and unrelated vendor configuration never leave the source.
      let codexConfig = URL(
        fileURLWithPath: Wire.canonical(
          AgentConfiguration.codexHome(locations).appendingPathComponent("config.toml").path))
      let config =
        (try? IO.existing(codexConfig)).map { String(decoding: $0, as: UTF8.self) } ?? ""
      let configured = TOMLParser.parse(config).root["features"]?.table ?? [:]
      let names = ["hooks", "memories", "external_agent_memory_import"]
      let lines = names.compactMap { name in configured[name]?.bool.map { "\(name) = \($0)" } }
      try IO.atomic(
        Data(("[features]\n" + lines.joined(separator: "\n") + "\n").utf8),
        to: temporary.appendingPathComponent(".codex/config.toml"))
      if let result = try? Run.command(
        executable.path, ["features", "list"], timeout: 10, environment: environment),
        result.status == 0
      {
        for line in result.output.components(separatedBy: "\n") {
          let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
          if let name = parts.first, names.contains(name), parts.count >= 3 {
            features[name] = VendorFeatures(
              stage: parts.dropFirst().dropLast().joined(separator: " "),
              enabled: parts.last == "true")
          }
        }
      }
    }
    return VendorSnapshot(
      checkedAt: Date().timeIntervalSince1970, versions: versions, features: features)
  }

  static func daily(_ locations: Locations) throws {
    if let cached = try? IO.decode(
      VendorSnapshot.self, locations.file("qualification/versions.json")),
      Calendar.current.isDate(Date(timeIntervalSince1970: cached.checkedAt), inSameDayAs: Date())
    {
      return
    }
    try IO.json(detect(locations), to: locations.file("qualification/versions.json"))
  }

  static func failure(
    _ vendor: String, current: VendorSnapshot, locations: Locations, hookHash: String?,
    language: SetupLanguage = .en
  ) -> String? {
    guard let version = current.versions[vendor] else {
      return language.text("CLI not installed", "未安装命令行客户端")
    }
    guard
      let receipt = try? IO.decode(
        VendorTestResult.self, locations.file("qualification/\(vendor).json")),
      receipt.vendor == vendor, Self.version(receipt.version ?? "") == version
    else {
      return language.text(
        "\(version) not yet self-tested; run memopier selftest",
        "\(version) 尚未自检；请运行 memopier selftest")
    }
    guard receipt.passed else {
      return language.text("Self-test failed: ", "自检失败（诊断原文）：")
        + receipt.failed.joined(separator: "; ")
    }
    guard let hookHash, hookHash == receipt.hook_sha256 else {
      return language.text(
        "Hook binary changed; run memopier selftest", "钩子程序已改变；请运行 memopier selftest")
    }
    guard receipt.runtime_source_hash == BuildInfo.sourceHash else {
      return language.text(
        "MemoPier runtime changed; run memopier selftest", "MemoPier 运行程序已改变；请运行 memopier selftest")
    }
    if vendor == "codex", current.features["hooks"]?.enabled != true {
      return language.text("Codex hooks feature is off or unavailable", "Codex 钩子功能已关闭或无法读取其状态")
    }
    return nil
  }

  static func run(_ locations: Locations, vendors: [String]) throws {
    guard
      let script = Resources.url("selftest", "py", subdirectory: "SelfTestResources"),
      let cli = Bundle.main.executableURL?.resolvingSymlinksInPath()
    else { throw MPError.invalid("Missing self-test resources") }
    try DataDirectory.prepare(locations)
    let snapshot = try detect(locations)
    try IO.json(snapshot, to: locations.file("qualification/versions.json"))
    var failures: [String] = []
    for vendor in vendors where snapshot.versions[vendor] != nil {
      print("Self-test: \(vendor) \(snapshot.versions[vendor]!) · isolated loopback")
      let result = try Run.command(
        "/usr/bin/env",
        [
          "python3", "-B", script.path, "--vendor", vendor,
          "--cli", cli.path, "--hook",
          cli.deletingLastPathComponent().appendingPathComponent("memopier-hook").path,
          "--home", locations.home.path, "--expected-version", snapshot.versions[vendor]!,
        ], timeout: 240, outputLimit: 1 << 20)
      let raw = Data(result.output.utf8)
      let receipt = try JSONDecoder().decode(VendorTestResult.self, from: raw)
      guard receipt.vendor == vendor else { throw MPError.invalid("Self-test vendor mismatch") }
      try IO.atomic(raw, to: locations.file("qualification/\(vendor).json"))
      print(result.output)
      if !receipt.passed || result.status != 0 { failures.append(vendor) }
    }
    if !failures.isEmpty {
      throw MPError.refused("Self-test failed: " + failures.joined(separator: ", "))
    }
  }
}

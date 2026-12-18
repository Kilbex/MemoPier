import Darwin
import Foundation
import MemoPierWire
import XCTest

@testable import MemoPierKit
@testable import MemoPierWriterKit

final class TranscriptReaderTests: FixtureTest {
  private typealias Row = [String: Any]

  private func log(_ path: String, _ rows: [Row]) throws -> URL {
    let file = locations.user(path)
    var bytes = Data()
    for row in rows {
      bytes.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
      bytes.append(10)
    }
    try IO.atomic(bytes, to: file)
    return file
  }

  private func read(_ host: AgentHost, _ file: URL, _ hook: MemoryJSON? = nil) throws -> TranscriptSession {
    let found = try XCTUnwrap(WriterTranscriptReader.inspect(host: host, url: file, hook: hook))
    let session = try XCTUnwrap(WriterTranscriptReader.read(host: host, url: file, hook: hook))
    XCTAssertEqual(found, session.identity)
    // Exercise the storage contract as well as the reader's pre-storage limits.
    var fields = session.fields
    fields["observed"] = .number(Date().timeIntervalSince1970)
    fields["filed_as"] = .string("started_here")
    _ = try WorkNote.validate(.object(fields), root: found.cwd, now: Date().timeIntervalSince1970)
    return session
  }

  func testClaudeScreensWholeQuotesBeforeCutsAndDropsToolsAndCopiedHistory() throws {
    let token = "ghp_" + String(repeating: "S", count: 36)
    let prompt = String(repeating: "x", count: 582) + " " + token + " more words here."
    let reply = String(repeating: "y", count: 11_982) + " " + token + " and a longer answer."
    let file = try log(".claude/projects/demo/claude-1.jsonl", [
      ["type": "user", "forkedFrom": ["sessionId": "parent"], "message": ["content": "copied"]],
      ["type": "user", "sessionId": "claude-1", "timestamp": "2026-01-01T00:00:00.123Z", "cwd": root.path,
       "version": "2.1.0", "gitBranch": "dev", "message": ["content": prompt]],
      ["type": "system", "subtype": "away_summary", "content": "old recap"],
      ["type": "user", "timestamp": "2026-01-01T00:01:00Z", "message": ["content": "Now finish."]],
      ["type": "assistant", "message": ["content": [
        ["type": "tool_use", "id": "b", "name": "Bash", "input": ["command": "hidden"]],
        ["type": "tool_use", "id": "e", "name": "Edit", "input": ["file_path": "a.swift"]],
        ["type": "tool_use", "id": "m", "name": "MultiEdit", "input": ["file_path": "./a.swift"]],
        ["type": "tool_use", "id": "w", "name": "Write", "input": ["file_path": "declined.txt"]],
        ["type": "tool_use", "id": "n", "name": "NotebookEdit", "input": ["notebook_path": "a.ipynb"]],
      ]]],
      ["type": "user", "message": ["content": [
        ["type": "tool_result", "tool_use_id": "b", "is_error": true, "content": "hidden"],
        ["type": "tool_result", "tool_use_id": "w", "is_error": true],
      ]]],
      ["type": "user", "isMeta": true, "message": ["content": "hidden"]],
      ["type": "assistant", "message": ["stop_reason": "end_turn", "content": [
        ["type": "thinking", "text": "hidden"], ["type": "text", "text": reply],
      ]]],
      ["type": "system", "timestamp": "2026-01-01T00:02:00Z", "subtype": "away_summary",
       "content": "Ready (disable recaps in /config)"],
    ])
    let result = try read(.claudeCode, file)
    let fields = result.fields
    XCTAssertEqual(fields["session"]?["agent_version"], .string("2.1.0"))
    XCTAssertEqual(fields["branch"], .string("dev"))
    XCTAssertEqual(try XCTUnwrap(fields["started"]?.number), 1_767_225_600.123, accuracy: 0.000_001)
    XCTAssertEqual(fields["last_record"], .number(1_767_225_720))
    XCTAssertEqual(fields["first_prompt"]?["text"]?.string?.count, 600)
    XCTAssertEqual(fields["last_reply"]?["text"]?.string?.count, 12_000)
    XCTAssertEqual(fields["last_prompt"]?["text"], .string("Now finish."))
    XCTAssertEqual(fields["recap"]?["text"], .string("Ready"))
    XCTAssertEqual(fields["ending"]?["kind"], .string("finished"))
    XCTAssertEqual(fields["commands"], .object(["run": .number(1), "failed": .number(1)]))
    XCTAssertEqual(fields["resume"], .string("claude --resume claude-1"))
    XCTAssertEqual(fields["writer_redactions"], .number(2))
    XCTAssertGreaterThan(fields["last_reply"]?["more"]?.number ?? 0, 0)
    let serialized = String(decoding: try Wire.encode(fields), as: UTF8.self)
    for excluded in ["copied", "hidden", "ghp_", "old recap"] { XCTAssertFalse(serialized.contains(excluded)) }
    XCTAssertEqual(result.files, [root.path + "/a.ipynb", root.path + "/a.swift"])
    XCTAssertEqual(fields["files_incomplete"], .bool(false))
  }

  private var metadata: Row {
    ["type": "session_meta", "payload": ["id": "thread-1", "cwd": root.path,
      "timestamp": "2026-01-01T00:00:00Z", "cli_version": "0.167", "git": ["branch": "main"]]]
  }
  private func event(_ payload: Row) -> Row { ["type": "event_msg", "payload": payload] }
  private func item(_ body: Row) -> Row { event(["type": "item_completed", "item": body]) }
  private func response(_ payload: Row) -> Row { ["type": "response_item", "payload": payload] }

  func testCodexPreservesOfficialMessagesAndCombinesCallsWithRecordedResults() throws {
    let patch = "*** Begin Patch\n*** Add File: new folder/a\n+body\n*** Update File: old\n*** Move to: new\n*** End Patch"
    let other = locations.home.appendingPathComponent("other/b.swift").path
    let file = try log(".codex/sessions/2026/01/01/rollout-a.jsonl", [
      metadata, response(["type": "message", "role": "user", "content": "injected"]),
      event(["type": "user_message", "message": "Start"]),
      item(["type": "UserMessage", "content": [["type": "text", "text": "Finish"]]]),
      event(["type": "user_message", "message": "heartbeat", "is_automated": true]),
      response(["type": "function_call", "name": "exec_command", "call_id": "cmd"]),
      response(["type": "function_call_output", "call_id": "cmd", "output": "Process exited with code 2"]),
      item(["type": "CommandExecution", "id": "cmd", "status": "failed", "exit_code": 2]),
      response(["type": "function_call", "name": "shell", "call_id": "cmd2"]),
      response(["type": "function_call_output", "call_id": "cmd2",
                "output": #"{"metadata":{"exit_code":0},"output":"exit_code: 12 is fixture data"}"#]),
      response(["type": "custom_tool_call", "name": "apply_patch", "input": patch, "call_id": "p"]),
      item(["type": "FileChange", "id": "p", "status": "completed", "changes": ["new folder/a": ["type": "add"]]]),
      response(["type": "function_call", "name": "write_file", "arguments": #"{"path":"temp"}"#, "call_id": "bad"]),
      event(["type": "patch_apply_end", "call_id": "bad", "success": false]),
      event(["type": "patch_apply_end", "success": true, "changes": [other: ["type": "update"]]]),
      response(["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Working"]]]),
      item(["type": "AgentMessage", "content": [["type": "text", "text": "Complete"]]]),
      event(["type": "task_complete", "error": NSNull()]),
    ])
    let result = try read(.codex, file)
    let fields = result.fields
    XCTAssertEqual(fields["session"]?["agent_version"], .string("0.167"))
    XCTAssertEqual(fields["first_prompt"]?["text"], .string("Start"))
    XCTAssertEqual(fields["last_prompt"]?["text"], .string("Finish"))
    XCTAssertEqual(fields["last_reply"]?["text"], .string("Complete"))
    XCTAssertEqual(fields["ending"]?["kind"], .string("finished"))
    XCTAssertEqual(fields["commands"], .object(["run": .number(2), "failed": .number(1)]))
    XCTAssertEqual(fields["resume"], .string("codex resume thread-1"))
    XCTAssertEqual(result.files, [other, root.path + "/new", root.path + "/new folder/a"].sorted())
    XCTAssertEqual(fields["files_incomplete"], .bool(false))
  }

  func testCodexBoundedTailRejectsBrokenEditsAndDoesNotInventAReport() throws {
    let file = try log("rollout.jsonl", [
      metadata, event(["type": "user_message", "message": "First"]),
      event(["type": "task_complete", "last_agent_message": "Older report"]),
      response(["type": "reasoning", "padding": String(repeating: "x", count: 3_050_000)]),
      event(["type": "user_message", "message": "Latest"]),
      response(["type": "function_call", "name": "apply_patch", "arguments": "not a patch"]),
      event(["type": "task_complete", "error": ["codex_error_info": "usage_limit_exceeded"]]),
    ])
    let result = try read(.codex, file)
    XCTAssertEqual(result.fields["first_prompt"]?["text"], .string("First"))
    XCTAssertEqual(result.fields["last_prompt"]?["text"], .string("Latest"))
    XCTAssertNil(result.fields["last_reply"])
    XCTAssertEqual(result.fields["ending"]?["kind"], .string("usage_limit"))
    XCTAssertEqual(result.fields["files_incomplete"], .bool(true))
    XCTAssertTrue(result.files.isEmpty)
  }

  func testOverlappingHeadAndTailDoNotDoubleCountAndMalformedTailIsIncomplete() throws {
    let padding = response(["type": "reasoning", "padding": String(repeating: "z", count: 99_500)])
    var rows = [metadata, event(["type": "user_message", "message": "Opening"]),
                response(["type": "reasoning", "padding": String(repeating: "z", count: 40_000)]),
                response(["type": "function_call", "name": "shell"])]
    rows.append(contentsOf: Array(repeating: padding, count: 30))
    rows.append(event(["type": "task_complete", "last_agent_message": "Complete"]))
    let file = try log("overlap.jsonl", rows)
    let result = try read(.codex, file)
    XCTAssertEqual(result.fields["commands"]?["run"], .number(1))
    XCTAssertEqual(result.fields["first_prompt"]?["text"], .string("Opening"))
    XCTAssertEqual(result.fields["last_reply"]?["text"], .string("Complete"))
    XCTAssertEqual(result.fields["files_incomplete"], .bool(true))

    let broken = try log("broken.jsonl", [metadata, event(["type": "user_message", "message": "First"])])
    let stream = try FileHandle(forWritingTo: broken)
    try stream.seekToEnd()
    try stream.write(contentsOf: Data(#"{"type":"response_item","payload":{"type":"function_call""#.utf8))
    try stream.close()
    let partial = try read(.codex, broken)
    XCTAssertEqual(partial.fields["files_incomplete"], .bool(true))
    XCTAssertNil(partial.fields["ending"])
  }

  private func gravityHook(_ reason: String) -> MemoryJSON {
    .object(["conversationId": .string("conversation-1"), "cwd": .string(root.path),
             "workspacePaths": .array([.string(root.path)]), "terminationReason": .string(reason),
             "hookEventName": .string("Stop")])
  }

  func testAntigravityTakesOnlyUserRequestAndPlannerResponseOnAllSurfaces() throws {
    func toolCall(_ name: String, _ key: String, _ file: String) -> Row {
      ["name": name, "args": [key: root.path + "/" + file]]
    }
    let calls = [
      toolCall("write_to_file", "TargetFile", "alpha"),
      toolCall("replace_file_content", "TargetFile", "beta"),
      toolCall("multi_replace_file_content", "TargetFile", "beta"),
      toolCall("write_file", "Path", "gamma"),
      toolCall("edit_file", "Path", "delta"),
    ]
    let rows: [Row] = [
      ["type": "USER_INPUT", "step_index": 0, "created_at": "2026-01-01T00:00:00Z",
       "content": "<USER_REQUEST>\nFix it\n</USER_REQUEST>\n<ADDITIONAL_METADATA>hidden"],
      ["type": "PLANNER_RESPONSE", "step_index": 1, "thinking": "hidden", "tool_calls": calls],
      ["type": "GENERIC", "content": "hidden"],
      ["type": "PLANNER_RESPONSE", "step_index": 2, "content": "Fixed."],
      ["type": "PLANNER_RESPONSE", "step_index": 1, "content": "replayed"],
    ]
    for (directory, surface) in [("antigravity", "desktop"), ("antigravity-cli", "terminal"), ("antigravity-ide", "ide")] {
      let file = try log(".gemini/\(directory)/brain/conversation-1/.system_generated/logs/transcript.jsonl", rows)
      XCTAssertNil(try WriterTranscriptReader.inspect(host: .antigravity, url: file, hook: nil))
      let result = try read(.antigravity, file, gravityHook("NO_TOOL_CALL"))
      XCTAssertEqual(result.fields["session"]?["surface"], .string(surface))
      XCTAssertEqual(result.fields["first_prompt"]?["text"], .string("Fix it"))
      XCTAssertEqual(result.fields["last_reply"]?["text"], .string("Fixed."))
      XCTAssertEqual(result.fields["ending"]?["kind"], .string("finished"))
      XCTAssertEqual(result.files, ["alpha", "beta", "delta", "gamma"].map { root.path + "/" + $0 })
    }
  }

  func testMissingOrEncryptedAntigravityNeedsStopAndNeverClaimsAZero() throws {
    let missing = locations.user(".gemini/antigravity/brain/conversation-1/.system_generated/logs/transcript.jsonl")
    let encrypted = locations.user(".gemini/antigravity/conversations/conversation-1.pb")
    try write(encrypted, "unreadable, not a transcript")
    for url in [missing, encrypted] {
      XCTAssertNil(try WriterTranscriptReader.read(host: .antigravity, url: url, hook: nil))
      for (reason, expected) in [("MAX_TOKEN_BUDGET_EXCEEDED", "usage_limit"), ("MAX_INVOCATIONS", "usage_limit"),
                                 ("USER_CANCELED", "stopped_by_user"), ("ERROR", "error")] {
        let session = try read(.antigravity, url, gravityHook(reason))
        XCTAssertEqual(session.fields["ending"]?["kind"], .string(expected))
        XCTAssertEqual(session.fields["files_incomplete"], .bool(true))
        XCTAssertNil(session.fields["commands"])
        XCTAssertNil(session.fields["transcript"])
      }
    }
  }

  func testScanUsesAnExplicitAntigravityWorkspaceAndRejectsConflictingHookRoots() throws {
    let file = try log(".gemini/antigravity/brain/conversation-1/.system_generated/logs/transcript.jsonl", [
      ["type": "USER_INPUT", "step_index": 0, "workspacePaths": [root.path], "content": "Check formatting."],
      ["type": "PLANNER_RESPONSE", "step_index": 1, "content": "Passed.", "terminationReason": "NO_TOOL_CALL"],
    ])
    let session = try read(.antigravity, file)
    XCTAssertEqual(session.identity, TranscriptIdentity(id: "conversation-1", cwd: root.path))
    XCTAssertEqual(session.fields["files_incomplete"], .bool(false))
    var hook = try XCTUnwrap(gravityHook("NO_TOOL_CALL").object)
    hook["workspacePaths"] = .array([.string(locations.home.path), .string(root.path)])
    XCTAssertEqual(try WriterTranscriptReader.inspect(host: .antigravity, url: file, hook: .object(hook)), session.identity)
    hook["workspacePaths"] = .array([.string(locations.home.path)])
    XCTAssertNil(try WriterTranscriptReader.inspect(host: .antigravity, url: file, hook: .object(hook)))
  }

  func testEditsRemainBoundedAndCannotEscapeThroughLinksOrTraversal() throws {
    let launch = root.appendingPathComponent("launch")
    try IO.mkdir(launch)
    try FileManager.default.createSymbolicLink(at: launch.appendingPathComponent("link"), withDestinationURL: locations.home)
    let header: Row = ["type": "session_meta", "payload": ["id": "edits", "cwd": launch.path]]
    let unsafe = try log("unsafe.jsonl", [
      header, event(["type": "patch_apply_end", "success": true,
                     "changes": ["../secret": [:], "link/private": [:], "line\nbreak": [:]]]),
    ])
    let skipped = try read(.codex, unsafe)
    XCTAssertTrue(skipped.files.isEmpty)
    XCTAssertEqual(skipped.fields["files_incomplete"], .bool(true))
    var changes: Row = [:]
    for n in 0...500 { changes["file-\(n)"] = ["type": "update"] }
    let file = try log("edits.jsonl", [
      header,
      event(["type": "patch_apply_end", "success": true, "changes": changes]),
    ])
    let result = try read(.codex, file)
    XCTAssertEqual(result.fields["files_incomplete"], .bool(true))
    XCTAssertEqual(result.files.count, 500)
    XCTAssertTrue(result.files.allSatisfy { $0.hasPrefix(launch.path + "/file-") })
  }

  func testClaudeErrorIsAnEndingAndALaterPromptRetiresThePriorRecap() throws {
    let file = try log("error.jsonl", [
      ["type": "user", "sessionId": "error-log", "cwd": root.path, "message": ["content": "Original"]],
      ["type": "assistant", "message": ["content": "Earlier reply.", "stop_reason": "end_turn"]],
      ["type": "system", "subtype": "away_summary", "content": "Earlier recap."],
      ["type": "user", "message": ["content": "Continue."]],
      ["type": "assistant", "isApiErrorMessage": true, "error": "rate_limit",
       "message": ["content": "Session limit reached."]],
    ])
    let session = try read(.claudeCode, file)
    XCTAssertEqual(session.fields["ending"]?["kind"], .string("usage_limit"))
    XCTAssertEqual(session.fields["last_reply"]?["text"], .string("Earlier reply."))
    XCTAssertNil(session.fields["recap"])
  }

  func testRejectsMismatchedIdentityUnsafePathsAndNonRegularSources() throws {
    let file = try log("source.jsonl", [metadata, event(["type": "user_message", "message": "hello"])])
    let otherHook: MemoryJSON = .object(["session_id": .string("other"), "cwd": .string(root.path)])
    XCTAssertNil(try WriterTranscriptReader.inspect(host: .codex, url: file, hook: otherHook))
    let otherRoot: MemoryJSON = .object(["session_id": .string("thread-1"), "cwd": .string(locations.home.path)])
    XCTAssertNil(try WriterTranscriptReader.read(host: .codex, url: file, hook: otherRoot))
    let link = locations.user("link.jsonl"), pipe = locations.user("pipe.jsonl")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
    for url in [link, pipe, file.appendingPathExtension("zst")] {
      XCTAssertNil(try WriterTranscriptReader.inspect(host: .codex, url: url, hook: nil))
    }
    let invalid = try log("invalid.jsonl", [
      ["type": "user", "sessionId": "abc;echo unsafe", "cwd": root.path, "message": ["content": "skip"]],
    ])
    XCTAssertNil(try WriterTranscriptReader.inspect(host: .claudeCode, url: invalid, hook: nil))
    let mixed = try log("mixed.jsonl", [
      ["type": "user", "sessionId": "a", "cwd": root.path, "message": ["content": "A"]],
      ["type": "assistant", "sessionId": "b", "message": ["content": "B"]],
    ])
    XCTAssertNil(try WriterTranscriptReader.read(host: .claudeCode, url: mixed, hook: nil))
    let checked = try XCTUnwrap(WriterTranscriptReader.inspect(host: .codex, url: file, hook: nil))
    _ = try log("source.jsonl", [
      ["type": "session_meta", "payload": ["id": "thread-1", "cwd": locations.home.path]],
      event(["type": "user_message", "message": "From another workspace"]),
    ])
    XCTAssertNil(try WriterTranscriptReader.read(host: .codex, url: file, hook: nil, expected: checked))
  }
}

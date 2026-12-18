import Foundation
import XCTest

@testable import MemoPierKit

final class TranscriptTests: FixtureTest {
  private func transcript(_ rows: [[String: Any]]) throws -> URL {
    let file = root.appendingPathComponent("transcript.jsonl")
    var bytes = Data()
    for row in rows {
      bytes.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
      bytes.append(10)
    }
    try IO.atomic(bytes, to: file)
    return file
  }

  func testBoundedOverlappingWindowsReadEachPromptOnceInOrder() throws {
    let prompts = (0..<120).map { "Prompt \($0)" }
    let file = try transcript(
      prompts.map {
        ["type": "user", "message": ["content": $0], "padding": String(repeating: "x", count: 900)]
      })
    let summary = try TranscriptReader.read(file, vendor: "claude", limit: 90_000)
    XCTAssertTrue(summary.bounded)
    XCTAssertEqual(summary.prompts.map { $0.0 }, prompts)
  }

  func testBoundedTailKeepsACompleteFirstLine() throws {
    let prompts = (0..<160).map { "Prompt \($0)" }
    let file = try transcript(
      prompts.map {
        ["type": "user", "message": ["content": $0], "padding": String(repeating: "x", count: 900)]
      })
    let bytes = try IO.read(file)
    let lines = bytes.split(separator: 10)
    let limit = lines.suffix(40).reduce(0) { $0 + $1.count + 1 }
    let summary = try TranscriptReader.read(file, vendor: "claude", limit: limit)
    XCTAssertEqual(summary.prompts.suffix(40).map { $0.0 }, Array(prompts.suffix(40)))
  }

  func testCodexMarkerInContentDoesNotSuppressUserPrompts() throws {
    let file = try transcript([
      [
        "type": "response_item", "timestamp": "first",
        "payload": [
          "type": "message", "role": "user",
          "content": [["type": "input_text", "text": "Always preserve the original evidence."]],
        ],
      ],
      [
        "type": "response_item",
        "payload": [
          "type": "message", "role": "assistant",
          "content": [["type": "output_text", "text": "user_message"]],
        ],
      ],
    ])
    for includeReplies in [true, false] {
      let summary = try TranscriptReader.read(
        file, vendor: "codex", includeReplies: includeReplies)
      XCTAssertEqual(summary.prompts.count, 1)
      XCTAssertEqual(summary.first?.text, "Always preserve the original evidence.")
    }
  }

  func testCodexUserEventsTakePrecedenceOverDuplicateAndAutomatedMessages() throws {
    let file = try transcript([
      [
        "type": "response_item",
        "payload": ["type": "message", "role": "user", "content": "Keep the evidence."],
      ],
      [
        "type": "event_msg",
        "payload": ["type": "user_message", "message": "Keep the evidence."],
      ],
      [
        "type": "response_item",
        "payload": ["type": "message", "role": "user", "content": "Run an automatic check."],
      ],
      [
        "type": "event_msg",
        "payload": [
          "type": "user_message", "message": "Run an automatic check.", "is_automated": true,
        ],
      ],
    ])
    let summary = try TranscriptReader.read(file, vendor: "codex")
    XCTAssertEqual(summary.prompts.map { $0.0 }, ["Keep the evidence."])
  }

  func testClaudeLargeToolResultsPreservePromptsEditsFailuresAndPlan() throws {
    let file = try transcript([
      ["type": "user", "timestamp": "first", "message": ["content": "必须保留原始证据。"]],
      [
        "type": "assistant",
        "message": [
          "content": [
            ["type": "tool_use", "id": "bash", "name": "Bash", "input": ["command": "run-tests"]],
            [
              "type": "tool_use", "name": "TodoWrite",
              "input": [
                "todos": [
                  ["content": "Verify the result", "status": "pending"],
                  ["content": "Done", "status": "completed"],
                ]
              ],
            ],
          ]
        ],
      ],
      [
        "type": "user",
        "message": [
          "content": [
            [
              "type": "tool_result", "tool_use_id": "bash", "is_error": false,
              "content": String(repeating: "ignored output ", count: 20000),
            ]
          ]
        ],
        "toolUseResult": [
          "filePath": "edited.swift", "originalFile": String(repeating: "x", count: 200000),
        ],
      ],
      [
        "type": "user", "timestamp": "failure",
        "message": [
          "content": [
            [
              "type": "tool_result", "tool_use_id": "bash", "is_error": true,
              "content": "test failed",
            ]
          ]
        ],
      ],
      [
        "type": "assistant",
        "message": ["content": [["type": "text", "text": "Ready for review"]]],
      ],
    ])
    let summary = try TranscriptReader.read(file, vendor: "claude")
    XCTAssertEqual(summary.prompts.count, 1)
    XCTAssertEqual(summary.first?.text, "必须保留原始证据。")
    XCTAssertEqual(summary.files, ["edited.swift"])
    XCTAssertEqual(summary.openItems, ["Verify the result"])
    XCTAssertTrue(summary.failures.first?.contains("run-tests") == true)
    XCTAssertEqual(summary.reply?.text, "Ready for review")
  }

  func testCodexReorderedKeysKeepFailedCommandsAndUnknownErrorDetails() throws {
    let file = try transcript([
      [
        "type": "event_msg",
        "payload": ["type": "user_message", "message": "Always preserve evidence."],
      ],
      [
        "type": "response_item",
        "payload": [
          "type": "function_call", "name": "exec_command",
          "call_id": "command", "arguments": "{\"cmd\":\"run-tests\"}",
        ],
      ],
      [
        "type": "response_item",
        "payload": [
          "type": "function_call_output", "call_id": "command",
          "output": "Process exited with code 1\nTest failed",
        ],
      ],
      [
        "type": "event_msg",
        "payload": [
          "type": "patch_apply_end", "success": true,
          "changes": ["edited.swift": ["diff": String(repeating: "x", count: 200000)]],
        ],
      ],
      [
        "type": "event_msg",
        "payload": ["type": "error", "vendor_specific": ["detail": "usage limit"]],
      ],
    ])
    let summary = try TranscriptReader.read(file, vendor: "codex")
    XCTAssertEqual(summary.first?.text, "Always preserve evidence.")
    XCTAssertTrue(summary.failures.first?.contains("run-tests") == true)
    XCTAssertEqual(summary.files, ["edited.swift"])
    XCTAssertEqual(summary.ending, "usage limit")
  }
}

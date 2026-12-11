import XCTest
import Foundation
@testable import LinkDigestMCPKit

final class MCPProtocolTests: XCTestCase {
  private func request(_ method: String, params: [String: Any] = [:], id: Any = 1) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
  }
  private func decode(_ data: Data?) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
  }
  private func initialize(_ server: inout MCPProtocol) throws {
    _ = server.respond(try request("initialize", params: ["protocolVersion": "2025-11-25", "clientInfo": ["name": "test", "version": "1"], "capabilities": [:]])) { _ in XCTFail("Initialize must not access app data"); return Data() }
  }
  func testLifecycleAndToolDiscoveryDoNotReadTheLibrary() throws {
    var server = MCPProtocol()
    let before = try decode(server.respond(request("tools/list")) { _ in XCTFail(); return Data() })
    XCTAssertNotNil(before["error"])
    try initialize(&server)
    let response = try decode(server.respond(request("tools/list")) { _ in XCTFail(); return Data() })
    let result = try XCTUnwrap(response["result"] as? [String: Any])
    let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
    XCTAssertTrue(tools.contains { $0["name"] as? String == "jizuo_discover_creator" })
    XCTAssertTrue(tools.contains { $0["name"] as? String == "jizuo_transcribe" })
    XCTAssertFalse(tools.contains { ($0["name"] as? String ?? "").contains("delete") })
    XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }).count, tools.count)
  }
  func testValidCallForwardsOnlyToolArgumentsAndPreservesStringID() throws {
    var server = MCPProtocol(); try initialize(&server)
    let response = try decode(server.respond(request("tools/call", params: ["name": "jizuo_status", "arguments": [:]], id: "abc")) { data in
      let params = try JSONSerialization.jsonObject(with: data) as! [String: Any]
      XCTAssertEqual(params["name"] as? String, "jizuo_status")
      return Data("{\"connected\":true}".utf8)
    })
    XCTAssertEqual(response["id"] as? String, "abc")
    XCTAssertEqual((response["result"] as? [String: Any])?["isError"] as? Bool, false)
  }
  func testInvalidArgumentsCannotReachApplication() throws {
    let bad: [[String: Any]] = [
      ["name": "jizuo_add_links", "arguments": ["urls": []]],
      ["name": "jizuo_add_links", "arguments": ["urls": ["https://example.org"], "download_video": "true"]],
      ["name": "jizuo_discover_creator", "arguments": ["url": "https://www.douyin.com/user/test", "limit": 100000]],
      ["name": "jizuo_search", "arguments": ["limit": true]],
      ["name": "jizuo_search", "arguments": ["limit": 1.2]],
      ["name": "jizuo_status", "arguments": ["shell": "anything"]],
      ["name": "jizuo_delete", "arguments": [:]],
      ["name": "jizuo_read", "arguments": [:]]
    ]
    for params in bad {
      var server = MCPProtocol(); try initialize(&server)
      let response = try decode(server.respond(request("tools/call", params: params)) { _ in XCTFail("Invalid call dispatched"); return Data() })
      XCTAssertEqual((response["result"] as? [String: Any])?["isError"] as? Bool, true)
    }
  }
  /// 合集（2026-09-29）：新增只读工具 jizuo_collections，jizuo_search 多一个可选的 collection。
  func testCollectionToolIsListedReadOnlyAndArgumentsAreValidated() throws {
    let tools = MCPTools.definitions
    let collections = try XCTUnwrap(tools.first { $0["name"] as? String == "jizuo_collections" })
    XCTAssertEqual((collections["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true)
    let search = try XCTUnwrap(tools.first { $0["name"] as? String == "jizuo_search" })
    let schema = try XCTUnwrap(search["inputSchema"] as? [String: Any])
    XCTAssertNotNil((schema["properties"] as? [String: Any])?["collection"])
    XCTAssertEqual(schema["required"] as? [String], [], "collection 是可选参数，不带它的调用照旧")
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_search", arguments: ["collection": "Claude Code 教程", "limit": 5]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_collections", arguments: [:]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_search", arguments: ["collection": 3]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_search", arguments: ["collection": ""]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_collections", arguments: ["collection": "x"]))
  }
  /// 批量转写（2026-10-29）：提交和停止要转写权限，查询只读；一批最多 20 条。
  func testBatchTranscriptionToolsAreListedAndValidated() throws {
    let tools = MCPTools.definitions
    func readOnly(_ name: String) throws -> Bool? {
      let tool = try XCTUnwrap(tools.first { $0["name"] as? String == name })
      return (tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool
    }
    XCTAssertEqual(try readOnly("jizuo_transcribe_batch"), false)
    XCTAssertEqual(try readOnly("jizuo_stop_transcribe_batch"), false)
    XCTAssertEqual(try readOnly("jizuo_transcribe_batch_status"), true)
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_transcribe_batch", arguments: ["task_ids": (0..<20).map { "t\($0)" }]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_transcribe_batch", arguments: ["task_ids": (0..<21).map { "t\($0)" }]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_transcribe_batch", arguments: ["task_ids": []]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_transcribe_batch", arguments: [:]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_transcribe_batch_status", arguments: [:]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_stop_transcribe_batch", arguments: ["batch_id": "b"]))
    let discovery = try XCTUnwrap(tools.first { $0["name"] as? String == "jizuo_discovery_status" })
    XCTAssertTrue((discovery["description"] as? String)?.contains("likes") == true)
  }
  func testUnavailableAppIsNotReportedAsSuccess() throws {
    var server = MCPProtocol(); try initialize(&server)
    let response = try decode(server.respond(request("tools/call", params: ["name": "jizuo_status"])) { _ in throw CocoaError(.fileNoSuchFile) })
    XCTAssertEqual((response["result"] as? [String: Any])?["isError"] as? Bool, true)
  }
  func testAppPermissionDenialIsToolError() throws {
    var server = MCPProtocol(); try initialize(&server)
    let response = try decode(server.respond(request("tools/call", params: ["name": "jizuo_status"])) { _ in Data("{\"error\":\"disabled\"}".utf8) })
    XCTAssertEqual((response["result"] as? [String: Any])?["isError"] as? Bool, true)
  }
  func testMalformedMessagesAndNotifications() throws {
    var server = MCPProtocol()
    XCTAssertNotNil(try decode(server.respond(Data("{".utf8)) { _ in Data() })["error"])
    XCTAssertNil(server.respond(Data("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}".utf8)) { _ in Data() })
    XCTAssertNotNil(try decode(server.respond(request("unknown")) { _ in Data() })["error"])
  }
  func testConfigUsesExactRelocatedAppPathWithoutShellEscapes() throws {
    let path = "/Applications/我的 App \"test\".app/Contents/MacOS/LinkDigestMCP"
    let config = try JSONSerialization.jsonObject(with: Data(MCPConfiguration.connectionJSON(executable: path).utf8)) as! [String: Any]
    let servers = config["mcpServers"] as! [String: [String: Any]]
    XCTAssertEqual(servers["jizuo"]?["command"] as? String, path)
    XCTAssertEqual(servers["jizuo"]?["args"] as? [String], [])
  }

  /// 2026-11-05：补的一批「读元数据 / 整理 / 编辑 / 翻译」工具，权限标注和必填参数要对。
  func testRecordAndManagementToolsAreListedWithCorrectPermissions() throws {
    let tools = MCPTools.definitions
    func tool(_ name: String) throws -> [String: Any] {
      try XCTUnwrap(tools.first { $0["name"] as? String == name })
    }
    func readOnly(_ name: String) throws -> Bool? {
      (try tool(name)["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool
    }
    XCTAssertEqual(try readOnly("jizuo_get_record"), true)
    XCTAssertEqual(try readOnly("jizuo_list_works"), true)
    XCTAssertEqual(try readOnly("jizuo_collections_manage"), false)
    XCTAssertEqual(try readOnly("jizuo_tags_manage"), false)
    XCTAssertEqual(try readOnly("jizuo_update_record"), false)
    XCTAssertEqual(try readOnly("jizuo_write_note"), false)
    XCTAssertEqual(try readOnly("jizuo_translate"), false)

    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_get_record", arguments: ["task_id": "t"]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_get_record", arguments: [:]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_list_works", arguments: ["creator_id": "c"]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_collections_manage", arguments: ["action": "create", "name": "n"]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_collections_manage", arguments: [:]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_tags_manage", arguments: ["action": "rename", "tag": "a", "name": "b"]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_update_record", arguments: ["task_id": "t", "title": "x"]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_write_note", arguments: ["task_id": "t", "body": "x"]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_write_note", arguments: ["task_id": "t"]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_translate", arguments: ["task_id": "t"]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_search", arguments: ["tag": "灵感", "platform": "x"]))
    let searchProperties = try XCTUnwrap((try tool("jizuo_search")["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
    XCTAssertNotNil(searchProperties["tag"])
    XCTAssertNotNil(searchProperties["platform"])
    XCTAssertNotNil(searchProperties["saved_after"])
  }

  func testWorkbenchAndBatchReadToolsAreListedWithCorrectPermissions() throws {
    let tools = MCPTools.definitions
    func readOnly(_ name: String) throws -> Bool? {
      let tool = try XCTUnwrap(tools.first { $0["name"] as? String == name })
      return (tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool
    }
    XCTAssertEqual(try readOnly("jizuo_batch_read"), true)
    XCTAssertEqual(try readOnly("jizuo_create_note"), false)
    XCTAssertEqual(try readOnly("jizuo_pieces"), true)
    XCTAssertEqual(try readOnly("jizuo_pieces_manage"), false)
    XCTAssertEqual(try readOnly("jizuo_methods"), true)
    XCTAssertEqual(try readOnly("jizuo_methods_manage"), false)
    XCTAssertEqual(try readOnly("jizuo_topics"), true)

    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_batch_read", arguments: ["task_ids": ["t1"], "layers": ["summary", "note"], "max_chars": 800]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_batch_read", arguments: ["task_ids": (0..<11).map { "t\($0)" }]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_create_note", arguments: ["title": "洞察", "body": "正文"]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_pieces_manage", arguments: ["action": "create", "spark": "一个新选题"]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_methods_manage", arguments: ["action": "add", "body": "先给一个反直觉的数据，再解释原因"]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_topics", arguments: ["verdict": "pending", "limit": 10]))
  }

  func testLibraryCleanupToolsAreListedWithCorrectPermissions() throws {
    let tools = MCPTools.definitions
    func readOnly(_ name: String) throws -> Bool? {
      let tool = try XCTUnwrap(tools.first { $0["name"] as? String == name })
      return (tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool
    }
    XCTAssertEqual(try readOnly("jizuo_audit_duplicates"), true)
    XCTAssertEqual(try readOnly("jizuo_merge_duplicates"), false)
    XCTAssertEqual(try readOnly("jizuo_move_to_trash"), false)
    XCTAssertFalse(tools.contains { ($0["name"] as? String ?? "").contains("delete") })

    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_audit_duplicates", arguments: [:]))
    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_audit_duplicates", arguments: ["include_semantic": false, "limit": 20]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_audit_duplicates", arguments: ["limit": 0]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_audit_duplicates", arguments: ["include_semantic": "yes"]))

    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_merge_duplicates", arguments: ["keep_task_id": "t1", "remove_task_ids": ["t2", "t3"]]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_merge_duplicates", arguments: ["keep_task_id": "t1", "remove_task_ids": []]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_merge_duplicates", arguments: ["remove_task_ids": ["t2"]]))

    XCTAssertNoThrow(try MCPTools.validate(name: "jizuo_move_to_trash", arguments: ["task_ids": ["t1"], "reason": "登录页废页"]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_move_to_trash", arguments: ["task_ids": []]))
    XCTAssertThrowsError(try MCPTools.validate(name: "jizuo_move_to_trash", arguments: ["task_ids": (0..<21).map { "t\($0)" }]))
  }
}

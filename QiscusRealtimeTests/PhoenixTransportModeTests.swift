//
//  PhoenixTransportModeTests.swift
//  QiscusRealtimeTests
//

import XCTest
@testable import QiscusRealtime

class PhoenixTransportModeTests: XCTestCase {

    // MARK: Mode

    func testModeParsing() {
        XCTAssertEqual(QiscusRealtimeTransportMode.from("mqtt"), .mqtt)
        XCTAssertEqual(QiscusRealtimeTransportMode.from("both"), .both)
        XCTAssertEqual(QiscusRealtimeTransportMode.from("phoenix"), .phoenix)
    }

    func testModeParsingTrimsAndLowercases() {
        XCTAssertEqual(QiscusRealtimeTransportMode.from("  Phoenix \n"), .phoenix)
        XCTAssertEqual(QiscusRealtimeTransportMode.from("BOTH"), .both)
        XCTAssertEqual(QiscusRealtimeTransportMode.from("MQTT"), .mqtt)
    }

    func testModeParsingFallsBackToMqtt() {
        XCTAssertEqual(QiscusRealtimeTransportMode.from(nil), .mqtt)
        XCTAssertEqual(QiscusRealtimeTransportMode.from(""), .mqtt)
        XCTAssertEqual(QiscusRealtimeTransportMode.from("websocket"), .mqtt)
        XCTAssertEqual(QiscusRealtimeTransportMode.from("phoenix2"), .mqtt)
    }

    // MARK: Realtime URL validation

    func testValidRealtimeURLs() {
        XCTAssertTrue(QiscusRealtimeTransportMode.isValidRealtimeURL("wss://realtime.example.com"))
        XCTAssertTrue(QiscusRealtimeTransportMode.isValidRealtimeURL("wss://realtime.example.com/socket/websocket"))
        XCTAssertTrue(QiscusRealtimeTransportMode.isValidRealtimeURL("wss://realtime.example.com:4443/socket"))
        XCTAssertTrue(QiscusRealtimeTransportMode.isValidRealtimeURL("WSS://realtime.example.com"))
        XCTAssertTrue(QiscusRealtimeTransportMode.isValidRealtimeURL("  wss://realtime.example.com  "))
    }

    func testInvalidRealtimeURLs() {
        XCTAssertFalse(QiscusRealtimeTransportMode.isValidRealtimeURL(nil))
        XCTAssertFalse(QiscusRealtimeTransportMode.isValidRealtimeURL(""))
        XCTAssertFalse(QiscusRealtimeTransportMode.isValidRealtimeURL("   "))
        XCTAssertFalse(QiscusRealtimeTransportMode.isValidRealtimeURL("ws://realtime.example.com"))
        XCTAssertFalse(QiscusRealtimeTransportMode.isValidRealtimeURL("https://realtime.example.com"))
        XCTAssertFalse(QiscusRealtimeTransportMode.isValidRealtimeURL("mqtt://realtime.example.com"))
        XCTAssertFalse(QiscusRealtimeTransportMode.isValidRealtimeURL("wss://"))
        XCTAssertFalse(QiscusRealtimeTransportMode.isValidRealtimeURL("wss:///socket"))
        XCTAssertFalse(QiscusRealtimeTransportMode.isValidRealtimeURL("realtime.example.com"))
        XCTAssertFalse(QiscusRealtimeTransportMode.isValidRealtimeURL("not a url"))
    }

    // MARK: Socket URL

    private func query(_ url: URL) -> [String: String] {
        var result: [String: String] = [:]
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        for item in items { result[item.name] = item.value ?? "" }
        return result
    }

    func testMakeURLAppendsTokenAndVsn() throws {
        let base = try XCTUnwrap(URL(string: "wss://rt.example.com/socket/websocket"))
        let url = try XCTUnwrap(PhoenixSocket.makeURL(base: base, token: "abc123"))
        XCTAssertEqual(url.scheme, "wss")
        XCTAssertEqual(url.host, "rt.example.com")
        XCTAssertEqual(url.path, "/socket/websocket")
        XCTAssertEqual(query(url)["token"], "abc123")
        XCTAssertEqual(query(url)["vsn"], "2.0.0")
    }

    func testMakeURLAddsDefaultPathForHostOnlyURL() throws {
        let url = try XCTUnwrap(PhoenixSocket.makeURL(base: try XCTUnwrap(URL(string: "wss://rt.example.com")), token: "t"))
        XCTAssertEqual(url.path, "/socket/websocket")
        let slash = try XCTUnwrap(PhoenixSocket.makeURL(base: try XCTUnwrap(URL(string: "wss://rt.example.com/")), token: "t"))
        XCTAssertEqual(slash.path, "/socket/websocket")
    }

    func testMakeURLCompletesAPhoenixJsStyleSocketPath() throws {
        let socket = try XCTUnwrap(PhoenixSocket.makeURL(base: try XCTUnwrap(URL(string: "wss://rt.example.com/socket")), token: "t"))
        XCTAssertEqual(socket.path, "/socket/websocket")
        let trailing = try XCTUnwrap(PhoenixSocket.makeURL(base: try XCTUnwrap(URL(string: "wss://rt.example.com/socket/")), token: "t"))
        XCTAssertEqual(trailing.path, "/socket/websocket")
        let full = try XCTUnwrap(PhoenixSocket.makeURL(base: try XCTUnwrap(URL(string: "wss://rt.example.com/socket/websocket")), token: "t"))
        XCTAssertEqual(full.path, "/socket/websocket")
    }

    func testMakeURLPreservesExistingQueryAndReplacesTokenAndVsn() throws {
        let base = try XCTUnwrap(URL(string: "wss://rt.example.com/socket/websocket?app=demo&token=old&vsn=1.0.0"))
        let url = try XCTUnwrap(PhoenixSocket.makeURL(base: base, token: "fresh"))
        let items = query(url)
        XCTAssertEqual(items["app"], "demo")
        XCTAssertEqual(items["token"], "fresh")
        XCTAssertEqual(items["vsn"], "2.0.0")
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.count, 3)
    }

    func testMakeURLPercentEncodesTokenSpecialCharacters() throws {
        let base = try XCTUnwrap(URL(string: "wss://rt.example.com/socket/websocket"))
        let url = try XCTUnwrap(PhoenixSocket.makeURL(base: base, token: "a+b/c=d&e"))
        XCTAssertTrue(url.absoluteString.contains("token=a%2Bb%2Fc%3Dd%26e"), url.absoluteString)
        XCTAssertEqual(query(url)["token"], "a+b/c=d&e")
    }

    func testRequestHasNoOriginHeader() throws {
        let url = try XCTUnwrap(URL(string: "wss://rt.example.com/socket/websocket?token=t&vsn=2.0.0"))
        let request = PhoenixURLSessionTransport.makeRequest(url: url)
        XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
        XCTAssertNil(request.allHTTPHeaderFields?["Origin"])
        XCTAssertEqual(request.url, url)
    }

    // MARK: Delegate store

    func testRealtimeDelegateIsHeldWeakly() {
        let store = PhoenixDelegateStore()
        var recorder: PhoenixRecorder? = PhoenixRecorder()
        store.realtime = recorder
        XCTAssertNotNil(store.realtime)
        recorder = nil
        XCTAssertNil(store.realtime)
    }

    func testPhoenixDelegateIsHeldWeakly() {
        let store = PhoenixDelegateStore()
        var recorder: PhoenixRecorder? = PhoenixRecorder()
        store.phoenix = recorder
        XCTAssertNotNil(store.phoenix)
        recorder = nil
        XCTAssertNil(store.phoenix)
    }
}

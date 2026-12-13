import Foundation
import Testing

@testable import ThermaCore

@Suite struct ProtocolTests {
    func parse(_ s: String) -> Result<HelperRequest, HelperProtocolError> { HelperProtocol.parse(line: Data(s.utf8)) }

    @Test func parsesValidCommands() {
        #expect(parse(#"{"cmd":"ping"}"#) == .success(.ping))
        #expect(parse(#"{"cmd":"auto"}"#) == .success(.auto))
        #expect(parse(#"{"cmd":"status"}"#) == .success(.status))
        #expect(parse(#"{"cmd":"set","rpm":[3000,3500.5]}"#) == .success(.set([3000, 3500.5])))
        #expect(parse("{\"cmd\":\"ping\"}\r") == .success(.ping))
    }

    @Test func rejectsInvalid() {
        #expect(parse("") == .failure(.empty))
        #expect(parse("not json") == .failure(.malformed))
        #expect(parse(#"{"cmd":"reboot"}"#) == .failure(.unknownCommand("reboot")))
        #expect(parse(#"{"cmd":"set"}"#) == .failure(.badRPM("missing")))
        #expect(parse(#"{"cmd":"set","rpm":[]}"#) == .failure(.badRPM("missing")))
        #expect(parse(#"{"cmd":"set","rpm":[-5]}"#) == .failure(.badRPM("out of range")))
        #expect(parse(#"{"cmd":"set","rpm":[99999]}"#) == .failure(.badRPM("out of range")))
        #expect(parse(#"{"cmd":"set","rpm":[1,2,3,4,5,6,7,8,9]}"#) == .failure(.badRPM("too many entries")))
        #expect(parse(#"{"cmd":"ping","rpm":[1]}"#) == .failure(.badRPM("unexpected for ping")))
        #expect(parse(#"{"cmd":"set","rpm":["a"]}"#) == .failure(.malformed))
        let huge = String(repeating: "x", count: HelperProtocol.maxLineBytes + 1)
        #expect(parse(huge) == .failure(.tooLong))
    }

    @Test func encodesLineDelimited() throws {
        let d = HelperProtocol.encode(.set([1, 2]))
        #expect(d.last == 0x0A)
        #expect(!d.dropLast().contains(0x0A))
        let back = try JSONDecoder().decode(HelperRequest.self, from: d)
        #expect(back == .set([1, 2]))
    }
}

@Suite(.serialized) struct SocketRoundtripTests {
    func tempSocket() -> String { "/tmp/therma-test-\(UInt32.random(in: 0...UInt32.max)).sock" }

    func rawRoundTrip(path: String, lines: [String]) -> [String] {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return ["socket failed"] }
        defer { close(s) }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else { return ["connect failed"] }
        var out: [String] = []
        var buf = Data()
        var tmp = [UInt8](repeating: 0, count: 1024)
        for l in lines {
            let d = Array((l + "\n").utf8)
            _ = write(s, d, d.count)
            while buf.firstIndex(of: 0x0A) == nil {
                let n = read(s, &tmp, tmp.count)
                if n <= 0 { return out }
                buf.append(tmp, count: n)
            }
            let nl = buf.firstIndex(of: 0x0A)!
            out.append(String(decoding: buf.subdata(in: buf.startIndex..<nl), as: UTF8.self))
            buf.removeSubrange(buf.startIndex...nl)
        }
        return out
    }

    @Test func serverAndClientRoundtripWithFakeWriter() throws {
        let path = tempSocket()
        let w = InMemorySMCWriter()
        let controller = FanController(writer: w, watchdogTimeout: 6)
        let server = HelperServer(path: path, mode: 0o600, peerCheck: allowCurrentUser, controller: controller)
        try server.start()
        defer { server.stop() }

        var st = stat()
        #expect(stat(path, &st) == 0)
        #expect(st.st_mode & 0o777 == 0o600)

        let client = ThermaHelperClient(path: path)
        defer { client.disconnect() }
        let ping = client.sendBlocking(.ping)
        #expect((try? ping.get().ok) == true)
        #expect(client.status == .connected)

        let set = try client.sendBlocking(.set([100, 4000])).get()
        #expect(set.ok && set.applied == [2317, 4000])
        #expect(w.value("F0Md") == 1)
        #expect(try client.sendBlocking(.status).get().forced == true)

        let auto = try client.sendBlocking(.auto).get()
        #expect(auto.ok && auto.forced == false)
        #expect(w.value("F0Md") == 0)
    }

    @Test func rawProtocolAndBadInput() throws {
        let path = tempSocket()
        let w = InMemorySMCWriter()
        let server = HelperServer(path: path, peerCheck: allowCurrentUser, controller: FanController(writer: w))
        try server.start()
        defer { server.stop() }
        let out = rawRoundTrip(path: path, lines: [#"{"cmd":"ping"}"#, "garbage", #"{"cmd":"set","rpm":[1e9]}"#, #"{"cmd":"ping"}"#])
        #expect(out.count == 4)
        #expect(out[0].contains(#""ok":true"#))
        #expect(out[1].contains(#""ok":false"#))
        #expect(out[2].contains(#""ok":false"#))
        #expect(out[3].contains(#""ok":true"#))
        #expect(w.writes.isEmpty)
    }

    @Test func oversizedLineClosesConnection() throws {
        let path = tempSocket()
        let server = HelperServer(path: path, peerCheck: allowCurrentUser, controller: FanController(writer: InMemorySMCWriter()))
        try server.start()
        defer { server.stop() }
        let out = rawRoundTrip(path: path, lines: [String(repeating: "a", count: 10_000)])
        #expect(out.first?.contains("too long") == true)
    }

    @Test func disconnectWhileForcedRestoresAuto() throws {
        let path = tempSocket()
        let w = InMemorySMCWriter()
        let server = HelperServer(path: path, peerCheck: allowCurrentUser, controller: FanController(writer: w))
        try server.start()
        defer { server.stop() }
        let client = ThermaHelperClient(path: path)
        #expect(try client.sendBlocking(.set([4000])).get().ok)
        #expect(w.value("F0Md") == 1)
        client.disconnect()
        for _ in 0..<40 where w.value("F0Md") != 0 { Thread.sleep(forTimeInterval: 0.05) }
        #expect(w.value("F0Md") == 0)
    }

    @Test func serverWatchdogWithRealTimers() throws {
        let path = tempSocket()
        let w = InMemorySMCWriter()
        let server = HelperServer(
            path: path, peerCheck: allowCurrentUser, controller: FanController(writer: w, watchdogTimeout: 0.5), tickInterval: 0.05)
        try server.start()
        defer { server.stop() }
        let client = ThermaHelperClient(path: path)
        defer { client.disconnect() }
        #expect(try client.sendBlocking(.set([4000])).get().ok)
        for _ in 0..<60 where w.value("F0Md") != 0 { Thread.sleep(forTimeInterval: 0.05) }
        #expect(w.value("F0Md") == 0, "connection is still open but silent → watchdog must fire")
    }

    @Test func clientReportsNotInstalledAndReconnects() throws {
        let path = tempSocket()
        let client = ThermaHelperClient(path: path)
        #expect(client.sendBlocking(.ping) == .failure(.notInstalled))
        #expect(client.status == .notInstalled)

        let server1 = HelperServer(path: path, peerCheck: allowCurrentUser, controller: FanController(writer: InMemorySMCWriter()))
        try server1.start()
        #expect((try? client.sendBlocking(.ping).get().ok) == true)
        server1.stop()
        Thread.sleep(forTimeInterval: 0.5)  // let the old connection threads notice the shutdown
        #expect(client.sendBlocking(.ping) == .failure(.notInstalled))
        #expect(client.status == .notInstalled)

        let server2 = HelperServer(path: path, peerCheck: allowCurrentUser, controller: FanController(writer: InMemorySMCWriter()))
        try server2.start()
        defer { server2.stop() }
        #expect((try? client.sendBlocking(.ping).get().ok) == true, "client reconnects after helper restart")
        #expect(client.status == .connected)
    }
}

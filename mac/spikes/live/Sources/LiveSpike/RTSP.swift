/// Minimal RTSP-over-TCP (interleaved) client for go2rtc's re-stream. No third-party code.
import Foundation
import Network

struct SDPInfo {
    var codec = ""            // "H264" or "H265"
    var control = "*"
    var paramSets: [Data] = []   // from sprop-*, in order (H.264: SPS,PPS; H.265: VPS,SPS,PPS)
}

struct RTPPacket {
    var seq: UInt16
    var timestamp: UInt32
    var marker: Bool
    var payload: Data
}

final class RTSPSession: @unchecked Sendable {
    let url: URL
    let queue: DispatchQueue
    var onSDP: ((SDPInfo) -> Void)?
    var onRTP: ((RTPPacket) -> Void)?
    var onClosed: ((String) -> Void)?

    private var conn: NWConnection?
    private var buf = Data()
    private var cseq = 0
    private var session: String?
    private var step = 0   // 0 describe, 1 setup, 2 play, 3 playing
    private var base = ""
    private var sdp = SDPInfo()
    private var closed = false
    private var keepAlive: DispatchSourceTimer?
    private var setupTimeout: DispatchSourceTimer?

    init(url: URL, queue: DispatchQueue) { self.url = url; self.queue = queue }

    func start() {
        let host = NWEndpoint.Host(url.host ?? "127.0.0.1")
        let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? 554))!
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let c = NWConnection(host: host, port: port, using: NWParameters(tls: nil, tcp: tcp))
        conn = c
        c.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                self.base = self.url.absoluteString
                self.request("DESCRIBE", self.base, ["Accept: application/sdp"])
                self.receive()
            case .failed(let e): self.close("conn failed \(e)")
            case .waiting(let e): self.close("conn waiting \(e)")
            case .cancelled: break
            default: break
            }
        }
        c.start(queue: queue)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 4)
        t.setEventHandler { [weak self] in if let s = self, s.step < 3 { s.close("handshake timeout") } }
        t.resume(); setupTimeout = t
    }

    func close(_ why: String) {
        guard !closed else { return }
        closed = true
        keepAlive?.cancel(); setupTimeout?.cancel()
        conn?.cancel()
        onClosed?(why)
    }

    private func request(_ method: String, _ uri: String, _ headers: [String]) {
        cseq += 1
        var s = "\(method) \(uri) RTSP/1.0\r\nCSeq: \(cseq)\r\nUser-Agent: SentinelLiveSpike\r\n"
        if let session { s += "Session: \(session)\r\n" }
        for h in headers { s += h + "\r\n" }
        s += "\r\n"
        conn?.send(content: s.data(using: .utf8), completion: .contentProcessed { _ in })
    }

    private func receive() {
        conn?.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isDone, err in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty { self.buf.append(data); self.parse() }
            if isDone || err != nil { self.close("eof/err \(String(describing: err))"); return }
            self.receive()
        }
    }

    private func parse() {
        while !buf.isEmpty && !closed {
            let b0 = buf[buf.startIndex]
            if b0 == 0x24 {   // '$' interleaved frame
                guard buf.count >= 4 else { return }
                let s = buf.startIndex
                let ch = buf[s + 1]
                let len = Int(buf[s + 2]) << 8 | Int(buf[s + 3])
                guard buf.count >= 4 + len else { return }
                let pkt = buf.subdata(in: (s + 4)..<(s + 4 + len))
                buf.removeSubrange(s..<(s + 4 + len))
                if ch == 0 { handleRTP(pkt) }
            } else {
                guard let r = buf.range(of: Data("\r\n\r\n".utf8)) else { return }
                let head = String(decoding: buf[buf.startIndex..<r.lowerBound], as: UTF8.self)
                var clen = 0
                for l in head.split(separator: "\r\n") where l.lowercased().hasPrefix("content-length:") {
                    clen = Int(l.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
                }
                guard buf.count >= (r.upperBound - buf.startIndex) + clen else { return }
                let body = buf.subdata(in: r.upperBound..<(r.upperBound + clen))
                buf.removeSubrange(buf.startIndex..<(r.upperBound + clen))
                handleResponse(head, body)
            }
        }
    }

    private func handleResponse(_ head: String, _ body: Data) {
        let lines = head.components(separatedBy: "\r\n")
        guard let status = lines.first, status.contains(" 200 ") else { close("bad status: \(lines.first ?? "")"); return }
        var hdr: [String: String] = [:]
        for l in lines.dropFirst() { if let i = l.firstIndex(of: ":") { hdr[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
        switch step {
        case 0:
            if let cb = hdr["content-base"] { base = cb }
            sdp = Self.parseSDP(String(decoding: body, as: UTF8.self))
            onSDP?(sdp)
            var ctl = sdp.control
            if !ctl.hasPrefix("rtsp://") { ctl = ctl == "*" ? base : base + (base.hasSuffix("/") ? "" : "/") + ctl }
            step = 1
            request("SETUP", ctl, ["Transport: RTP/AVP/TCP;unicast;interleaved=0-1"])
        case 1:
            session = hdr["session"].map { String($0.split(separator: ";")[0]) }
            step = 2
            request("PLAY", base, ["Range: npt=0.000-"])
        case 2:
            step = 3
            setupTimeout?.cancel()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 20, repeating: 20)
            t.setEventHandler { [weak self] in self?.request("OPTIONS", self?.base ?? "*", []) }
            t.resume(); keepAlive = t
        default: break
        }
    }

    static func parseSDP(_ text: String) -> SDPInfo {
        var info = SDPInfo(); var inVideo = false
        for raw in text.components(separatedBy: .newlines) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("m=") { inVideo = l.hasPrefix("m=video"); continue }
            guard inVideo else { continue }
            if l.hasPrefix("a=control:") { info.control = String(l.dropFirst(10)) }
            if l.hasPrefix("a=rtpmap:") {
                let parts = l.split(separator: " ")
                if parts.count > 1 { info.codec = String(parts[1].split(separator: "/")[0]).uppercased() }
                if info.codec == "HEVC" { info.codec = "H265" }
            }
            if l.hasPrefix("a=fmtp:") {
                var kv: [String: String] = [:]
                let body = l.drop { $0 != " " }.dropFirst()
                for p in body.split(separator: ";") {
                    let q = p.trimmingCharacters(in: .whitespaces)
                    if let e = q.firstIndex(of: "=") { kv[String(q[..<e])] = String(q[q.index(after: e)...]) }
                }
                if let s = kv["sprop-parameter-sets"] { info.paramSets = s.split(separator: ",").compactMap { Data(base64Encoded: String($0)) } }
                else {
                    for k in ["sprop-vps", "sprop-sps", "sprop-pps"] { if let v = kv[k], let d = Data(base64Encoded: v) { info.paramSets.append(d) } }
                }
            }
        }
        return info
    }

    private func handleRTP(_ d: Data) {
        guard d.count >= 12 else { return }
        let s = d.startIndex
        let cc = Int(d[s] & 0x0f)
        let ext = d[s] & 0x10 != 0
        var off = 12 + cc * 4
        if ext { guard d.count >= off + 4 else { return }; off += 4 + (Int(d[s + off + 2]) << 8 | Int(d[s + off + 3])) * 4 }
        guard d.count > off else { return }
        var padLen = 0
        if d[s] & 0x20 != 0 { padLen = Int(d[d.endIndex - 1]) }
        let seq = UInt16(d[s + 2]) << 8 | UInt16(d[s + 3])
        let ts = UInt32(d[s + 4]) << 24 | UInt32(d[s + 5]) << 16 | UInt32(d[s + 6]) << 8 | UInt32(d[s + 7])
        let payload = Data(d[(s + off)..<(d.endIndex - padLen)])
        onRTP?(RTPPacket(seq: seq, timestamp: ts, marker: d[s + 1] & 0x80 != 0, payload: payload))
    }
}

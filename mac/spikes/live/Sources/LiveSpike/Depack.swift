/// RTP depacketizers (RFC 6184 H.264, RFC 7798 H.265) producing access units.
import Foundation

struct AccessUnit {
    var nals: [Data]          // without start codes
    var rtpTimestamp: UInt32
    var completedAt: UInt64   // DispatchTime uptime ns when the marker packet arrived
}

final class Depacketizer {
    let isHEVC: Bool
    private var nals: [Data] = []
    private var fu = Data()
    private var lastSeq: UInt16?
    private var corrupt = false
    var onAU: ((AccessUnit) -> Void)?
    var lostPackets = 0

    init(hevc: Bool) { isHEVC = hevc }

    func push(_ p: RTPPacket) {
        if let l = lastSeq, p.seq != l &+ 1 { lostPackets += 1; corrupt = true; fu = Data() }
        lastSeq = p.seq
        let d = p.payload
        guard let b0 = d.first else { return }
        let s = d.startIndex
        if isHEVC {
            let t = (b0 >> 1) & 0x3f
            switch t {
            case 48:
                var i = 2
                while i + 2 <= d.count { let n = Int(d[s + i]) << 8 | Int(d[s + i + 1]); i += 2; if i + n > d.count { break }; nals.append(Data(d[(s + i)..<(s + i + n)])); i += n }
            case 49:
                guard d.count > 3 else { break }
                let fh = d[s + 2]
                if fh & 0x80 != 0 { fu = Data([(b0 & 0x81) | ((fh & 0x3f) << 1), d[s + 1]]) }
                fu.append(d[(s + 3)...])
                if fh & 0x40 != 0 { if !fu.isEmpty { nals.append(fu) }; fu = Data() }
            default: nals.append(d)
            }
        } else {
            let t = b0 & 0x1f
            switch t {
            case 24:
                var i = 1
                while i + 2 <= d.count { let n = Int(d[s + i]) << 8 | Int(d[s + i + 1]); i += 2; if i + n > d.count { break }; nals.append(Data(d[(s + i)..<(s + i + n)])); i += n }
            case 28:
                guard d.count > 2 else { break }
                let fh = d[s + 1]
                if fh & 0x80 != 0 { fu = Data([(b0 & 0xe0) | (fh & 0x1f)]) }
                fu.append(d[(s + 2)...])
                if fh & 0x40 != 0 { if !fu.isEmpty { nals.append(fu) }; fu = Data() }
            default: nals.append(d)
            }
        }
        if p.marker {
            if !corrupt && !nals.isEmpty {
                onAU?(AccessUnit(nals: nals, rtpTimestamp: p.timestamp, completedAt: DispatchTime.now().uptimeNanoseconds))
            }
            nals = []; corrupt = false
        }
    }
}

// A WebSocket to /api/playback/ws with URLSessionWebSocketTask. One link per recorder session: Playback opens a
// fresh socket for every seek that needs new footage (the same as web/js/playback.js), so a link never has to
// tell old frames from new ones. All callbacks arrive on the main queue.
import Foundation

final class WSLink: NSObject, URLSessionWebSocketDelegate {
    private var session: URLSession!
    private var task: URLSessionWebSocketTask!
    private(set) var open = false
    private var finished = false
    var onText: ((String) -> Void)?
    var onData: ((Data) -> Void)?
    /// (close code or nil, error). code is nil when the handshake itself failed (no HTTP 101): that is what a
    /// server-side close-before-accept (4404/4409/4401/4403) looks like to URLSession.
    var onClose: ((Int?, Error?, Int?) -> Void)?

    init(url: URL) {
        super.init()
        session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: .main)
        var req = URLRequest(url: url)
        req.setValue(nil, forHTTPHeaderField: "Origin")   // the server compares Origin with Host when one is sent; a native client sends none
        task = session.webSocketTask(with: req)
        task.maximumMessageSize = 64 << 20
        task.resume()
        receive()
    }

    private func receive() {
        task.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.finished else { return }
                switch result {
                case .success(.string(let s)): self.onText?(s); self.receive()
                case .success(.data(let d)): self.onData?(d); self.receive()
                case .success: self.receive()
                case .failure(let e): self.finish(e)
                }
            }
        }
    }

    private func finish(_ e: Error?) {
        guard !finished else { return }
        finished = true
        let code = task.closeCode == .invalid ? nil : task.closeCode.rawValue
        let status = (task.response as? HTTPURLResponse)?.statusCode
        let cb = onClose
        session.invalidateAndCancel()
        cb?(code, e, status)
    }

    func send(_ text: String) {
        guard !finished else { return }
        task.send(.string(text)) { _ in }
    }

    func close() {
        guard !finished else { return }
        finished = true
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) { open = true }
}

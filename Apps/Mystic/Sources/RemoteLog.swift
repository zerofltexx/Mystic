import Foundation
import Network
import os

/// Sends each session-log line to the PC as a UDP datagram on port 5514, so the log can be read
/// live there (`nc -klu 5514`) without the TV in view. Until the app knows the PC's address,
/// lines wait in a short buffer. Lines also go to the system log (subsystem com.mystic.streaming).
final class RemoteLog: @unchecked Sendable {
    static let port: UInt16=5514
    private let queue=DispatchQueue(label:"com.mystic.streaming.remote-log")
    private let logger=Logger(subsystem:"com.mystic.streaming",category:"session")
    private let prefix: String
    // Only touched on `queue`.
    private var connection: NWConnection?
    private var host: String?
    private var pending: [String]=[]
    private var enabled=true

    init(app: String,build: String,device: String) { prefix="\(app) \(build) \(device)" }

    /// The PC's address; lines go there from now on.
    func target(_ host: String) {
        queue.async { [self] in
            guard host != self.host else { return }
            self.host=host
            connection?.cancel();connection=nil
            if enabled { open() }
        }
    }
    func setEnabled(_ on: Bool) {
        queue.async { [self] in
            enabled=on
            if !on { connection?.cancel();connection=nil;pending.removeAll() } else if host != nil,connection == nil { open() }
        }
    }
    func send(_ line: String) {
        logger.log("\(line,privacy:.public)")
        queue.async { [self] in
            guard enabled else { return }
            let text="\(prefix) | \(line)"
            if let connection { transmit(text,on:connection) } else {
                pending.append(text)
                if pending.count > 500 { pending.removeFirst(pending.count-500) }
            }
        }
    }
    private func open() {
        guard let host,let port=NWEndpoint.Port(rawValue:Self.port) else { return }
        let connection=NWConnection(host:NWEndpoint.Host(host),port:port,using:.udp)
        self.connection=connection
        connection.start(queue:queue)
        let waiting=pending;pending.removeAll()
        transmit("\(prefix) | Log connected to \(host):\(Self.port).",on:connection)
        for line in waiting { transmit(line,on:connection) }
    }
    private func transmit(_ text: String,on connection: NWConnection) {
        // One line a datagram, well under a typical MTU.
        let data=Data(text.utf8.prefix(1200))
        connection.send(content:data,completion:.idempotent)
    }
}

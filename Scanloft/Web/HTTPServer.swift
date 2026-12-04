import Foundation
import Network

/// A deliberately small HTTP/1.1 server: GET only, one request per connection.
/// It exists so a browser on the same network can open the web viewer.
final class HTTPServer {
    typealias Handler = (HTTPRequest) async -> HTTPResponse

    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.scanloft.webviewer")
    private let handler: Handler

    /// Pass nil to let the system pick a free port.
    init(port: UInt16?, handler: @escaping Handler) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // Never offer captures over a mobile-data interface.
        parameters.prohibitedInterfaceTypes = [.cellular]
        if let port, let endpointPort = NWEndpoint.Port(rawValue: port) {
            listener = try NWListener(using: parameters, on: endpointPort)
        } else {
            listener = try NWListener(using: parameters)
        }
        self.handler = handler
    }

    /// `onState` is called on the main queue with the listener's state and its real port.
    func start(onState: @escaping (NWListener.State, UInt16?) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            let port = self?.listener.port?.rawValue
            DispatchQueue.main.async { onState(state, port) }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
    }

    /// Whether a connection has delivered a complete request yet. Touched only on `queue`.
    private final class Progress {
        var hasRequest = false
    }

    private func accept(_ connection: NWConnection) {
        let progress = Progress()
        connection.start(queue: queue)
        // Drop clients that connect and never send a request. Once a request has arrived
        // the timer no longer applies, so slow conversions and long downloads are not cut off.
        queue.asyncAfter(deadline: .now() + 20) { [weak connection] in
            if !progress.hasRequest { connection?.cancel() }
        }
        read(from: connection, buffer: Data(), progress: progress)
    }

    /// Request headers can arrive split across several packets, so accumulate until complete.
    private func read(from connection: NWConnection, buffer: Data, progress: Progress) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let chunk { buffer.append(chunk) }

            switch HTTPRequestParser.parse(buffer) {
            case .request(let request):
                progress.hasRequest = true
                Task.detached(priority: .userInitiated) {
                    let response = await self.handler(request)
                    self.send(response, on: connection)
                }
            case .incomplete:
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.read(from: connection, buffer: buffer, progress: progress)
                }
            case .tooLarge:
                progress.hasRequest = true
                self.send(.text(431, "Request too large."), on: connection)
            case .invalid:
                progress.hasRequest = true
                self.send(.text(400, "Bad request."), on: connection)
            }
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        connection.send(content: response.serialized(), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

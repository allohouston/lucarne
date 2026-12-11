import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// The MCP Streamable HTTP transport on 127.0.0.1 only: POST /mcp carries JSON-RPC and answers in JSON, DELETE /mcp
/// ends a session, GET /mcp (no server-sent stream) is refused. Every request needs `Authorization: Bearer <token>`;
/// a browser page cannot reach it (Host and Origin must be local).
public final class MCPHTTPServer {
    public enum StartError: LocalizedError {
        case portInUse(Int)
        case other(String)

        public var errorDescription: String? {
            switch self {
            case .portInUse(let port): return String(localized: "le port \(port) est déjà utilisé", bundle: .module)
            case .other(let message): return message
            }
        }
    }

    private let core: MCPServerCore
    /// The client name of a token, nil when it is unknown or revoked.
    private let authorize: (String) -> String?
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var channel: Channel?
    public private(set) var port: Int = 0

    public init(core: MCPServerCore, authorize: @escaping (String) -> String?) {
        self.core = core
        self.authorize = authorize
    }

    deinit {
        try? group.syncShutdownGracefully()
    }

    public func start(port: Int) throws {
        let core = self.core
        let authorize = self.authorize
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 32)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline(withErrorHandling: true).flatMap {
                    channel.pipeline.addHandler(MCPHTTPHandler(core: core, authorize: authorize, port: port))
                }
            }
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 4)
        do {
            channel = try bootstrap.bind(host: "127.0.0.1", port: port).wait()
            self.port = port
        } catch let error as IOError where error.errnoCode == EADDRINUSE {
            throw StartError.portInUse(port)
        } catch {
            throw StartError.other(error.localizedDescription)
        }
    }

    public func stop() {
        try? channel?.close().wait()
        channel = nil
    }
}

private final class MCPHTTPHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private static let maxBody = 4 * 1024 * 1024

    private let core: MCPServerCore
    private let authorize: (String) -> String?
    private let port: Int
    private var head: HTTPRequestHead?
    private var body = ByteBuffer()
    private var tooLarge = false

    init(core: MCPServerCore, authorize: @escaping (String) -> String?, port: Int) {
        self.core = core
        self.authorize = authorize
        self.port = port
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            self.head = head
            body.clear()
            tooLarge = false
        case .body(var chunk):
            if body.readableBytes + chunk.readableBytes > Self.maxBody {
                tooLarge = true
            } else {
                body.writeBuffer(&chunk)
            }
        case .end:
            guard let head else { return }
            self.head = nil
            respond(to: head, context: context)
        }
    }

    private func respond(to head: HTTPRequestHead, context: ChannelHandlerContext) {
        let keepAlive = head.isKeepAlive
        func send(_ status: HTTPResponseStatus, _ body: Data? = nil, headers extra: [(String, String)] = []) {
            var headers = HTTPHeaders()
            headers.add(name: "Content-Length", value: String(body?.count ?? 0))
            if body != nil { headers.add(name: "Content-Type", value: "application/json") }
            for (name, value) in extra { headers.add(name: name, value: value) }
            headers.add(name: "Connection", value: keepAlive ? "keep-alive" : "close")
            context.write(wrapOutboundOut(.head(HTTPResponseHead(version: head.version, status: status, headers: headers))), promise: nil)
            if let body {
                var buffer = context.channel.allocator.buffer(capacity: body.count)
                buffer.writeBytes(body)
                context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            }
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                if !keepAlive { context.close(promise: nil) }
            }
        }
        func error(_ status: HTTPResponseStatus, _ message: String) {
            let object: [String: Any] = ["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32000, "message": message]]
            send(status, try? JSONSerialization.data(withJSONObject: object))
        }

        // A page in a browser could reach 127.0.0.1 through a name it controls: the Host must be local, and an
        // Origin, when there is one, too.
        let host = head.headers.first(name: "Host")?.lowercased() ?? ""
        guard Self.isLocal(host: host, port: port) else { return error(.forbidden, "Forbidden host") }
        if let origin = head.headers.first(name: "Origin"), !Self.isLocal(origin: origin) {
            return error(.forbidden, "Forbidden origin")
        }
        guard head.uri == "/mcp" || head.uri.hasPrefix("/mcp?") else { return error(.notFound, "Not found") }
        let authorization = head.headers.first(name: "Authorization") ?? ""
        guard authorization.lowercased().hasPrefix("bearer "),
              let client = authorize(String(authorization.dropFirst(7)).trimmingCharacters(in: .whitespaces)) else {
            return error(.unauthorized, "Unknown or revoked token: create one in Lucarne › Settings › Agents (MCP)")
        }
        let session = head.headers.first(name: "Mcp-Session-Id")

        switch head.method {
        case .POST:
            guard !tooLarge else { return error(.payloadTooLarge, "Request too large") }
            let data = Data(body.readableBytesView)
            let core = self.core
            let eventLoop = context.eventLoop
            Task {
                let reply = await core.handle(body: data, client: client, sessionId: session)
                eventLoop.execute {
                    let status = HTTPResponseStatus(statusCode: reply.status)
                    send(status, reply.body, headers: reply.sessionId.map { [("Mcp-Session-Id", $0)] } ?? [])
                }
            }
        case .DELETE:
            guard let session else { return error(.badRequest, "Missing Mcp-Session-Id") }
            send(core.endSession(session) ? .ok : .notFound)
        case .GET:
            send(.methodNotAllowed, nil, headers: [("Allow", "POST, DELETE")])
        default:
            send(.methodNotAllowed, nil, headers: [("Allow", "POST, DELETE")])
        }
    }

    static func isLocal(host: String, port: Int) -> Bool {
        ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)", "127.0.0.1", "localhost"].contains(host)
    }

    static func isLocal(origin: String) -> Bool {
        guard let url = URL(string: origin.lowercased()), let host = url.host else { return false }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

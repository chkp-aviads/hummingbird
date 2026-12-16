//
// This source file is part of the Hummingbird server framework project
// Copyright (c) the Hummingbird authors
//
// See LICENSE.txt for license information
// SPDX-License-Identifier: Apache-2.0
//

import AsyncHTTPClient
import HTTPTypes
import HummingbirdCore
import HummingbirdHTTP2
import Logging
import NIOCore
import NIOEmbedded
import NIOHPACK
import NIOHTTP1
import NIOHTTP2
import NIOPosix
import Testing

/// Tests for the HTTP2Channel configuration hooks: NIOHTTP2 handler configuration, max age,
/// connection-specific field removal and per-stream frame handlers.
struct HTTP2ConfigurationTests {
    static let noopResponder: HTTPChannelHandler.Responder = { _, responseWriter, _ in
        try await responseWriter.writeResponse(.init(status: .ok))
    }

    /// Collects the frames a client-side NIOHTTP2Handler decodes from the server's bytes.
    final class FrameRecorder: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTP2Frame
        var frames: [HTTP2Frame.FramePayload] = []
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            self.frames.append(self.unwrapInboundIn(data).payload)
        }
    }

    /// Sets up `HTTP2Channel` on an embedded server channel and a client channel that decodes
    /// whatever the server writes.
    struct EmbeddedPair {
        let server = EmbeddedChannel()
        let client = EmbeddedChannel()
        let recorder = FrameRecorder()

        init(configuration: HTTP2Channel.Configuration) throws {
            let http2 = HTTP2Channel(responder: HTTP2ConfigurationTests.noopResponder, configuration: configuration)
            _ = try http2.setup(channel: self.server, logger: Logger(label: "test")).wait()
            try self.client.pipeline.syncOperations.addHandlers([NIOHTTP2Handler(mode: .client), self.recorder])
            let address = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
            try self.server.connect(to: address).wait()
            try self.client.connect(to: address).wait()
        }

        /// Moves every byte the server wrote into the client.
        func deliverServerOutput() throws {
            while let buffer = try self.server.readOutbound(as: ByteBuffer.self) {
                try self.client.writeInbound(buffer)
            }
        }
    }

    @Test func testInitialSettingsAreAdvertised() throws {
        var handlerConfiguration = NIOHTTP2Handler.Configuration()
        handlerConfiguration.connection.initialSettings = [
            HTTP2Setting(parameter: .maxConcurrentStreams, value: 32),
            HTTP2Setting(parameter: .maxHeaderListSize, value: 65536),
            HTTP2Setting(parameter: .enableConnectProtocol, value: 1),
        ]
        let pair = try EmbeddedPair(configuration: .init(http2HandlerConfiguration: handlerConfiguration))
        try pair.deliverServerOutput()

        let settings = pair.recorder.frames.compactMap { payload -> HTTP2Settings? in
            if case .settings(.settings(let settings)) = payload { return settings }
            return nil
        }.first
        #expect(settings?.contains(HTTP2Setting(parameter: .maxConcurrentStreams, value: 32)) == true)
        #expect(settings?.contains(HTTP2Setting(parameter: .maxHeaderListSize, value: 65536)) == true)
        #expect(settings?.contains(HTTP2Setting(parameter: .enableConnectProtocol, value: 1)) == true)
    }

    @Test func testMaxAgeTimeoutIsStoredAndSendsGoAway() throws {
        let configuration = HTTP2Channel.Configuration(maxAgeTimeout: .seconds(5))
        #expect(configuration.maxAgeTimeout == .seconds(5))

        let pair = try EmbeddedPair(configuration: configuration)
        try pair.deliverServerOutput()
        let isGoAway = { (payload: HTTP2Frame.FramePayload) -> Bool in
            if case .goAway = payload { return true }
            return false
        }
        #expect(!pair.recorder.frames.contains(where: isGoAway))

        pair.server.embeddedEventLoop.advanceTime(by: .seconds(6))
        try pair.deliverServerOutput()
        #expect(pair.recorder.frames.contains(where: isGoAway))
    }

    @Test func testConnectionSpecificFieldsAreRemoved() async throws {
        let eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        defer { #expect(throws: Never.self) { try eventLoopGroup.syncShutdownGracefully() } }
        let logger = Logger(label: "Hummingbird")

        var tlsConfiguration = try getClientTLSConfiguration()
        tlsConfiguration.certificateVerification = .noHostnameVerification
        try await withHTTPClient(.init(tlsConfiguration: tlsConfiguration)) { httpClient in
            try await testServer(
                responder: { _, responseWriter, channel in
                    var head = HTTPResponse(status: .ok)
                    head.headerFields[.connection] = "close, X-Hop"
                    head.headerFields[HTTPField.Name("X-Hop")!] = "1"
                    head.headerFields[HTTPField.Name("Keep-Alive")!] = "timeout=5"
                    head.headerFields[HTTPField.Name("Proxy-Connection")!] = "keep-alive"
                    head.headerFields[.transferEncoding] = "chunked"
                    head.headerFields[.upgrade] = "h2c"
                    head.headerFields[HTTPField.Name("X-Kept")!] = "1"
                    var bodyWriter = try await responseWriter.writeHead(head)
                    try await bodyWriter.write(channel.allocator.buffer(string: "Hello"))
                    var trailers = HTTPFields()
                    trailers[.connection] = "close"
                    trailers[HTTPField.Name("X-Trailer")!] = "1"
                    try await bodyWriter.finish(trailers)
                },
                httpChannelSetup: .http2Upgrade(tlsConfiguration: getServerTLSConfiguration()),
                configuration: .init(address: .hostname(port: 0), serverName: testServerName),
                eventLoopGroup: eventLoopGroup,
                logger: logger
            ) { port in
                let request = HTTPClientRequest(url: "https://localhost:\(port)/")
                let response = try await httpClient.execute(request, deadline: .now() + .seconds(30))
                #expect(response.status == .ok)
                #expect(response.version == .http2)
                // Transfer-Encoding isn't checked: AHC's HTTP2-to-HTTP1 client codec adds `chunked` itself
                // when there is no Content-Length. Had the server sent it, NIOHTTP2 would have rejected
                // the HEADERS frame and this request would have failed.
                for name in ["Connection", "X-Hop", "Keep-Alive", "Proxy-Connection", "Upgrade"] {
                    #expect(response.headers[name].isEmpty, "\(name) should have been removed")
                }
                #expect(response.headers["X-Kept"] == ["1"])
                let body = try await response.body.collect(upTo: .max)
                #expect(String(buffer: body) == "Hello")
            }
        }
    }

    /// Marks whether the request HEADERS frame ended the stream, the way a proxy needs to know
    /// whether a request without Content-Length has a body.
    final class EndStreamMarker: ChannelInboundHandler, RemovableChannelHandler {
        typealias InboundIn = HTTP2Frame.FramePayload
        typealias InboundOut = HTTP2Frame.FramePayload
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard case .headers(var headers) = self.unwrapInboundIn(data) else {
                context.fireChannelRead(data)
                return
            }
            headers.headers.add(name: "x-end-stream", value: headers.endStream ? "1" : "0")
            context.fireChannelRead(self.wrapInboundOut(.headers(headers)))
        }
    }

    @Test func testAdditionalStreamFrameHandlersSeeFrames() async throws {
        let eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        defer { #expect(throws: Never.self) { try eventLoopGroup.syncShutdownGracefully() } }
        let logger = Logger(label: "Hummingbird")

        var tlsConfiguration = try getClientTLSConfiguration()
        tlsConfiguration.certificateVerification = .noHostnameVerification
        try await withHTTPClient(.init(tlsConfiguration: tlsConfiguration)) { httpClient in
            try await testServer(
                responder: { request, responseWriter, _ in
                    var head = HTTPResponse(status: .ok)
                    head.headerFields[HTTPField.Name("x-end-stream")!] = request.headers[HTTPField.Name("x-end-stream")!]
                    try await responseWriter.writeResponse(head)
                },
                httpChannelSetup: .http2Upgrade(
                    tlsConfiguration: getServerTLSConfiguration(),
                    configuration: .init(additionalStreamFrameHandlers: { [EndStreamMarker()] })
                ),
                configuration: .init(address: .hostname(port: 0), serverName: testServerName),
                eventLoopGroup: eventLoopGroup,
                logger: logger
            ) { port in
                let get = HTTPClientRequest(url: "https://localhost:\(port)/")
                let getResponse = try await httpClient.execute(get, deadline: .now() + .seconds(30))
                #expect(getResponse.version == .http2)
                #expect(getResponse.headers["x-end-stream"] == ["1"])

                var post = HTTPClientRequest(url: "https://localhost:\(port)/")
                post.method = .POST
                post.body = .bytes(ByteBuffer(string: "body"))
                let postResponse = try await httpClient.execute(post, deadline: .now() + .seconds(30))
                #expect(postResponse.headers["x-end-stream"] == ["0"])
            }
        }
    }
}

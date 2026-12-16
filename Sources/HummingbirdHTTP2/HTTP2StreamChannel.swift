//
// This source file is part of the Hummingbird server framework project
// Copyright (c) the Hummingbird authors
//
// See LICENSE.txt for license information
// SPDX-License-Identifier: Apache-2.0
//

import HTTPTypes
import HummingbirdCore
import Logging
import NIOCore
import NIOHTTPTypes
import NIOHTTPTypesHTTP2

/// HTTP2 Child channel for processing an HTTP2 stream
@available(hummingbird 2.0, *)
struct HTTP2StreamChannel: ServerChildChannel {
    typealias Value = NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>
    typealias Configuration = HTTP1Channel.Configuration

    ///  Initialize HTTP2StreamChannel
    /// - Parameters:
    ///   - responder: Function returning a HTTP response for a HTTP request
    ///   - configuration: HTTP2 stream channel configuration
    init(
        responder: @escaping HTTPChannelHandler.Responder,
        configuration: Configuration = .init(),
        additionalFrameHandlers: @escaping @Sendable () -> [any RemovableChannelHandler] = { [] }
    ) {
        self.configuration = configuration
        self.responder = responder
        self.additionalFrameHandlers = additionalFrameHandlers
    }

    /// Setup child channel for HTTP2 stream
    /// - Parameters:
    ///   - channel: Child channel
    ///   - logger: Logger used during setup
    /// - Returns: Object to process input/output on child channel
    func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Value> {
        channel.eventLoop.makeCompletedFuture {
            try channel.pipeline.syncOperations.addHandlers(self.additionalFrameHandlers())
            try channel.pipeline.syncOperations.addHandler(HTTP2FramePayloadToHTTPServerCodec())
            try channel.pipeline.syncOperations.addHandler(HTTP2ConnectionSpecificFieldsRemover())
            try channel.pipeline.syncOperations.addHandlers(self.configuration.additionalChannelHandlers())
            try channel.pipeline.syncOperations.addHandler(
                HTTPConnectionStateHandler(
                    idleTimeout: self.configuration.idleTimeout,
                    quiesceTimeout: self.configuration.quiesceTimeout,
                    logger: logger
                )
            )
            return try HTTP1Channel.Value(wrappingChannelSynchronously: channel)
        }
    }

    /// handle single HTTP request/response
    /// - Parameters:
    ///   - asyncChannel: NIOAsyncChannel handling HTTP parts
    ///   - logger: Logger to use while processing messages
    func handle(
        value asyncChannel: NIOCore.NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>,
        logger: Logging.Logger
    ) async {
        do {
            try await withTaskCancellationHandler {
                try await asyncChannel.executeThenClose { inbound, outbound in
                    var iterator = inbound.makeAsyncIterator()

                    // read first part, verify it is a head
                    guard let part = try await iterator.next() else { return }
                    guard case .head(let head) = part else {
                        throw HTTPChannelError.unexpectedHTTPPart(part)
                    }
                    let request = Request(
                        head: head,
                        bodyIterator: iterator
                    )
                    let responseWriter = ResponseWriter(outbound: outbound)
                    try await self.responder(request, responseWriter, asyncChannel.channel)
                    // Wait until inbound stream is finished. NIO will end the stream once
                    // it receives the HTTP part `.end`. This shouldnt be necessary as calling
                    // write should guarantee data is written
                    while try await iterator.next() != nil {}
                }
            } onCancel: {
                asyncChannel.channel.close(mode: .input, promise: nil)
            }
        } catch {
            // we got here because we failed to either read or write to the channel
            logger.trace("Failed to read/write to Channel. Error: \(error)")
        }
    }

    let responder: HTTPChannelHandler.Responder
    let configuration: Configuration
    let additionalFrameHandlers: @Sendable () -> [any RemovableChannelHandler]
}

/// Removes connection-specific fields from outbound HTTP2 responses and trailers.
///
/// HTTP/2 forbids them (RFC 9113 section 8.2.2) and NIOHTTP2 rejects a message carrying one, so a
/// `Connection: close` or `Transfer-Encoding: chunked` set by a responder, or copied from an
/// HTTP/1.1 upstream by a proxy, would otherwise fail the whole stream.
@available(hummingbird 2.0, *)
final class HTTP2ConnectionSpecificFieldsRemover: ChannelOutboundHandler, RemovableChannelHandler {
    typealias OutboundIn = HTTPResponsePart
    typealias OutboundOut = HTTPResponsePart

    static let keepAlive = HTTPField.Name("Keep-Alive")!
    static let proxyConnection = HTTPField.Name("Proxy-Connection")!

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        switch self.unwrapOutboundIn(data) {
        case .head(var response):
            Self.removeConnectionSpecificFields(&response.headerFields)
            context.write(self.wrapOutboundOut(.head(response)), promise: promise)
        case .end(.some(var trailers)):
            Self.removeConnectionSpecificFields(&trailers)
            context.write(self.wrapOutboundOut(.end(trailers)), promise: promise)
        case .body, .end(.none):
            context.write(data, promise: promise)
        }
    }

    static func removeConnectionSpecificFields(_ fields: inout HTTPFields) {
        // Fields named in `Connection` are connection-specific too (RFC 9110 section 7.6.1)
        if let connection = fields[.connection] {
            for token in connection.split(separator: ",") {
                // A field name can't contain whitespace, so dropping it all trims the token
                if let fieldName = HTTPField.Name(token.filter { $0 != " " && $0 != "\t" }) {
                    fields[fieldName] = nil
                }
            }
        }
        fields[.connection] = nil
        fields[Self.keepAlive] = nil
        fields[Self.proxyConnection] = nil
        fields[.transferEncoding] = nil
        fields[.upgrade] = nil
    }
}

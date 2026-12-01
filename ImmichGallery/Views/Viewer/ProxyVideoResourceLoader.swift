import AVFoundation
import Foundation

/// Feeds Immich's HTTP byte ranges to AVFoundation through the account's proxy.
@MainActor
final class ProxyVideoResourceLoader: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    let url: URL
    private let client: ImmichClient
    private let assetID: String
    private let session: URLSession
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var metadata: (length: Int64, type: String)?
    private var stopped = false

    init(client: ImmichClient, assetID: String) {
        self.client = client
        self.assetID = assetID
        var components = URLComponents()
        components.scheme = "immich-video"
        components.host = "asset"
        components.path = "/" + assetID
        url = components.url!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 60
        configuration.httpAdditionalHeaders = ["User-Agent": ImmichClient.userAgent]
        session = client.dedicatedSession(configuration)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !stopped, request.request.url == url else { return false }
        let id = ObjectIdentifier(request)
        requests[id] = Task { [weak self] in
            guard let self else { return }
            defer { self.requests.removeValue(forKey: id) }
            do {
                try await self.load(request)
                try Task.checkCancellation()
                request.finishLoading()
            } catch {
                if !Task.isCancelled { request.finishLoading(with: error) }
            }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        requests[ObjectIdentifier(request)]?.cancel()
    }

    func stop() {
        stopped = true
        for request in requests.values { request.cancel() }
        requests.removeAll()
        client.invalidateSession(session)
    }

    private func load(_ request: AVAssetResourceLoadingRequest) async throws {
        try Task.checkCancellation()
        let data = request.dataRequest
        var offset = max(data?.requestedOffset ?? 0, data?.currentOffset ?? 0)
        let (requestedEnd, overflow) = (data?.requestedOffset ?? 0).addingReportingOverflow(Int64(data?.requestedLength ?? 0))
        guard offset >= 0, !overflow else { throw URLError(.badURL) }
        let end = data?.requestsAllDataToEndOfResource == true ? Int64.max : requestedEnd

        if metadata == nil, data == nil || offset >= end {
            _ = try await fetch(offset: 0, length: 1)
        }
        if let metadata { try describe(metadata, for: request) }
        guard let data else { return }

        while offset < min(end, metadata?.length ?? Int64.max) {
            let remaining = min(end, metadata?.length ?? Int64.max) - offset
            let length = Int(min(remaining, Int64(ProxiedVideoRange.maximumLength)))
            let chunk = try await fetch(offset: offset, length: length)
            try describe((chunk.totalLength, chunk.contentType), for: request)
            data.respond(with: chunk.data)
            offset += Int64(chunk.data.count)
        }
    }

    private func fetch(offset: Int64, length: Int) async throws -> ProxiedVideoRange {
        let chunk = try await client.videoRange(assetID, offset: offset, length: length, session: session)
        try Task.checkCancellation()
        if let metadata, metadata.length != chunk.totalLength || metadata.type != chunk.contentType {
            throw URLError(.badServerResponse)
        }
        metadata = (chunk.totalLength, chunk.contentType)
        return chunk
    }

    private func describe(_ metadata: (length: Int64, type: String), for request: AVAssetResourceLoadingRequest) throws {
        guard let info = request.contentInformationRequest else { return }
        if let allowed = info.allowedContentTypes, !allowed.contains(metadata.type) {
            throw URLError(.cannotDecodeContentData)
        }
        info.contentType = metadata.type
        info.contentLength = metadata.length
        info.isByteRangeAccessSupported = true
    }
}

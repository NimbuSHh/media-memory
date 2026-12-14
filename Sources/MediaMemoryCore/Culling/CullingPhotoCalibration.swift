import Foundation

extension CullingAutoAnalyzer {
    /// Lives for exactly one HTTP exchange. The caller still validates each
    /// parsed row and checks the source after applying its prediction.
    struct PhotoPredictions: Sendable {
        var values: [String: Result<CullingLearnedAesthetic?, Error>] = [:]

        func value(for input: CullingAnalysisInput, inspector: CullingMediaInspector) async throws -> CullingLearnedAesthetic? {
            try Task.checkCancellation()
            if let result = values[input.asset.id] { return try result.get() }
            return try await inspector.learnedAesthetic(asset: input.asset, url: input.url)
        }
    }

    nonisolated static func calibratedCompletion(request: URLRequest, modelID: String, session: URLSession,
        evidence: [BatchEvidence], inspector: CullingMediaInspector,
        overlap: Bool = PipelineOptions.overlapRawCalibration) async throws -> (Completion, PhotoPredictions) {
        guard overlap, evidence.contains(where: \.isRaw) else {
            return (try await completion(request: request, requestedModelID: modelID, session: session), .init())
        }

        // One child, bounded by the original request and the existing inspector gate.
        // A retry cannot start a second pass. Transports without an upload callback
        // fall back to the normal per-row prediction after the response.
        let (uploaded, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let inputs = evidence.filter(\.isRaw).map(\.input)
        async let predictions = predictAfterUpload(uploaded, inputs: inputs, inspector: inspector)
        defer { signal.finish() }
        let response = try await completion(request: request, requestedModelID: modelID, session: session) {
            signal.yield(())
            signal.finish()
        }
        signal.finish()
        return try await (response, predictions)
    }

    private nonisolated static func predictAfterUpload(_ uploaded: AsyncStream<Void>, inputs: [CullingAnalysisInput],
                                                      inspector: CullingMediaInspector) async throws -> PhotoPredictions {
        var predictions = PhotoPredictions()
        var iterator = uploaded.makeAsyncIterator()
        guard await iterator.next() != nil else { return predictions }
        PipelineTiming.mark("culling_uploaded", id: PipelineTiming.cullingID)
        for input in inputs {
            try Task.checkCancellation()
            do {
                let value = try await inspector.learnedAesthetic(asset: input.asset, url: input.url)
                predictions.values[input.asset.id] = .success(value)
            } catch is CancellationError { throw CancellationError() }
            catch { predictions.values[input.asset.id] = .failure(error) }
        }
        return predictions
    }
}

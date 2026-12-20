import Foundation

/// The selected bytes include the quotes of a string and the original spelling
/// of every escape and number. Keys and surrounding separators stay in the file.
nonisolated struct JSONValueExport: Sendable {
    private let source: any JSONStructureSource
    private let range: Range<Int64>
    private let sourceURL: URL?

    static func canExport(_ node: JSONStructureNode) -> Bool {
        node.isComplete && !node.containsErrors && !node.byteRange.isEmpty
            && node.kind != .document && node.kind != .invalid
    }

    init(index: JSONStructureIndex, node: JSONStructureNode, sourceURL: URL?) throws {
        guard Self.canExport(node) else { throw JSONStructureIndexError.copyUnavailable }
        source = try index.sourceForExport(of: node)
        range = node.byteRange
        self.sourceURL = sourceURL
    }

    func write(
        to destination: URL,
        expectedDestination: FileFingerprint?,
        cancellation: CancellationToken,
        progress: ((SaveProgress) -> Void)? = nil
    ) throws {
        if cancellation.isCancelled { throw CancellationError() }
        try TabularExportSink.validateDestination(
            destination, expected: expectedDestination, originalURL: sourceURL
        )
        let sink = try TabularExportSink(
            targetURL: destination, format: .jsonLines, headers: nil,
            expectedDestination: expectedDestination
        )
        defer { sink.cancel() }
        var offset = range.lowerBound
        while offset < range.upperBound {
            if cancellation.isCancelled { throw CancellationError() }
            let end = offset + min(1 << 20, range.upperBound - offset)
            let chunk = try source.data(in: offset..<end)
            guard chunk.count == end - offset else { throw JSONStructureIndexError.corruptIndex }
            try chunk.withUnsafeBytes { try sink.appendRawBytes($0) }
            offset = end
            progress?(SaveProgress(
                bytesWritten: offset - range.lowerBound,
                totalBytes: range.upperBound - range.lowerBound
            ))
        }
        try sink.finish(isCancelled: { cancellation.isCancelled })
    }
}

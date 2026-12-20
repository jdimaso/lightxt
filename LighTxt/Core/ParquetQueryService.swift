import CDuckDB
import Darwin
import Foundation

/// Errors emitted by the bounded, read-only Parquet query path.
public nonisolated enum ParquetQueryError: Error, LocalizedError, Equatable {
    case runtimeUnavailable(String)
    case incompatibleRuntime(expected: String, actual: String)
    case malformedFile(String)
    case invalidColumn(Int)
    case invalidPage(offset: Int64, limit: Int)
    case invalidFilter(String)
    case sourceChanged
    case queryFailed(String)
    case cancelled
    case closed

    public var errorDescription: String? {
        switch self {
        case let .runtimeUnavailable(reason):
            return "The built-in Parquet reader could not be loaded. \(reason)"
        case let .incompatibleRuntime(expected, actual):
            return "The built-in Parquet reader is version \(actual); LighTxt requires \(expected)."
        case let .malformedFile(reason):
            return "This is not a readable Parquet file. \(reason)"
        case let .invalidColumn(column):
            return "Parquet column \(column + 1) is outside the available schema."
        case let .invalidPage(offset, limit):
            return "The Parquet page request is invalid (offset \(offset), limit \(limit))."
        case let .invalidFilter(reason):
            return "The Parquet filter is too large. \(reason)"
        case .sourceChanged:
            return "The Parquet file changed on disk. Reload it to read the updated file."
        case let .queryFailed(reason):
            return "The Parquet query failed. \(reason)"
        case .cancelled:
            return "The Parquet query was cancelled."
        case .closed:
            return "This Parquet document is no longer open."
        }
    }
}

public nonisolated struct ParquetColumn: Sendable, Equatable, Hashable {
    public let index: Int
    public let name: String
    public let typeName: String
    public let isNullable: Bool

    public init(index: Int, name: String, typeName: String, isNullable: Bool) {
        self.index = index
        self.name = name
        self.typeName = typeName
        self.isNullable = isNullable
    }

    /// DuckDB reports nested Parquet logical types as STRUCT/MAP/UNION names
    /// or with LIST/ARRAY square-bracket suffixes. Keep this schema-derived so
    /// scalar strings that merely happen to contain JSON-like text never gain
    /// structured expansion behavior.
    public var isStructured: Bool {
        let normalized = typeName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return normalized.hasPrefix("STRUCT(")
            || normalized.hasPrefix("MAP(")
            || normalized.hasPrefix("LIST(")
            || normalized.hasPrefix("UNION(")
            || normalized.hasSuffix("]")
    }

    var isNumeric: Bool {
        switch typeName.uppercased() {
        case "TINYINT", "SMALLINT", "INTEGER", "BIGINT", "HUGEINT",
             "UTINYINT", "USMALLINT", "UINTEGER", "UBIGINT", "UHUGEINT", "FLOAT", "DOUBLE":
            return true
        default:
            return typeName.hasPrefix("DECIMAL(") && !isStructured
        }
    }
}

public nonisolated struct ParquetMetadata: Sendable, Equatable {
    /// The default bounded page projection, in file order.
    public let columns: [ParquetColumn]
    /// The physical schema, indexed independently of the displayed projection.
    public let allColumns: [ParquetColumn]
    public let totalColumnCount: Int
    public let rowCount: Int64
    public let fileSize: Int64
    public let engineVersion: String

    public init(
        columns: [ParquetColumn],
        totalColumnCount: Int,
        rowCount: Int64,
        fileSize: Int64,
        engineVersion: String,
        allColumns: [ParquetColumn]? = nil
    ) {
        self.columns = columns
        self.allColumns = allColumns ?? columns
        self.totalColumnCount = totalColumnCount
        self.rowCount = rowCount
        self.fileSize = fileSize
        self.engineVersion = engineVersion
    }
}

public nonisolated enum ParquetFilterValue: Sendable, Equatable, Hashable {
    case null
    case text(String)

    public var displayText: String {
        switch self {
        case .null: return "NULL"
        case let .text(value): return value.isEmpty ? "Empty string" : "\u{201C}\(value)\u{201D}"
        }
    }
}

public nonisolated struct ParquetColumnFilter: Sendable, Equatable, Hashable {
    public let column: Int
    public let containsText: String
    public let containsCaseSensitive: Bool
    public let selectedValues: Set<ParquetFilterValue>

    public init(
        column: Int,
        containsText: String = "",
        containsCaseSensitive: Bool = false,
        selectedValues: Set<ParquetFilterValue> = []
    ) {
        self.column = column
        self.containsText = containsText
        self.containsCaseSensitive = containsCaseSensitive
        self.selectedValues = selectedValues
    }

    public var isEmpty: Bool { containsText.isEmpty && selectedValues.isEmpty }
}

public nonisolated enum ParquetSortOrder: Sendable, Equatable, Hashable {
    case ascending
    case descending
}

public nonisolated struct ParquetSortDescriptor: Sendable, Equatable, Hashable {
    public let column: Int
    public let order: ParquetSortOrder

    public init(column: Int, order: ParquetSortOrder) {
        self.column = column
        self.order = order
    }
}

public nonisolated struct ParquetTableQuery: Sendable, Equatable, Hashable {
    public let filters: [ParquetColumnFilter]
    public let sort: ParquetSortDescriptor?

    /// Ordered physical column indexes. A nil selection uses the default page projection.
    public let projectedColumnIndexes: [Int]?

    public init(
        filters: [ParquetColumnFilter] = [],
        sort: ParquetSortDescriptor? = nil,
        projectedColumnIndexes: [Int]? = nil
    ) {
        self.filters = filters.filter { !$0.isEmpty }.sorted { $0.column < $1.column }
        self.sort = sort
        self.projectedColumnIndexes = projectedColumnIndexes
    }

    var fitsFilterByteBudget: Bool {
        var remaining = ParquetQueryService.Limits.maximumAggregateFilterBytes
        for filter in filters {
            remaining -= filter.containsText.utf8.count
            if remaining < 0 { return false }
            for case let .text(value) in filter.selectedValues {
                remaining -= value.utf8.count
                if remaining < 0 { return false }
            }
        }
        return true
    }

    func projectedColumns(in metadata: ParquetMetadata) throws -> [ParquetColumn] {
        guard let indexes = projectedColumnIndexes else { return metadata.columns }
        guard !indexes.isEmpty, indexes.count <= metadata.columns.count,
              Set(indexes).count == indexes.count else {
            throw ParquetQueryError.queryFailed("Choose between one and \(metadata.columns.count) distinct columns.")
        }
        return try indexes.map { index in
            guard metadata.allColumns.indices.contains(index) else {
                throw ParquetQueryError.invalidColumn(index)
            }
            return metadata.allColumns[index]
        }
    }
}

public nonisolated struct ParquetCell: Sendable, Equatable {
    public let value: String?
    public let isTruncated: Bool

    public init(value: String?, isTruncated: Bool) {
        self.value = value
        self.isTruncated = isTruncated
    }

    public var displayText: String { value ?? "NULL" }
}

public nonisolated struct ParquetPage: Sendable, Equatable {
    public let offset: Int64
    public let totalRowCount: Int64
    /// Stable physical row ordinals from the selected Parquet source. UI
    /// detail requests key by these ordinals rather than filtered/sorted row
    /// offsets, so paging cannot display a detail value on the wrong record.
    public let sourceRowOrdinals: [Int64]
    public let rows: [[ParquetCell]]

    public init(
        offset: Int64,
        totalRowCount: Int64,
        sourceRowOrdinals: [Int64] = [],
        rows: [[ParquetCell]]
    ) {
        self.offset = offset
        self.totalRowCount = totalRowCount
        self.sourceRowOrdinals = sourceRowOrdinals
        self.rows = rows
    }
}

public nonisolated struct TabularCellDetail: Sendable, Equatable {
    public let value: String?
    public let isTruncated: Bool

    public init(value: String?, isTruncated: Bool) {
        self.value = value
        self.isTruncated = isTruncated
    }
}

public nonisolated struct ParquetStructuredCellDetail: Sendable, Equatable {
    public let sourceRowOrdinal: Int64
    public let column: Int
    public let json: String?
    public let isTruncated: Bool

    public init(
        sourceRowOrdinal: Int64,
        column: Int,
        json: String?,
        isTruncated: Bool
    ) {
        self.sourceRowOrdinal = sourceRowOrdinal
        self.column = column
        self.json = json
        self.isTruncated = isTruncated
    }
}

public nonisolated struct ParquetUniqueValue: Sendable, Equatable {
    public let value: ParquetFilterValue
    public let count: Int64

    public init(value: ParquetFilterValue, count: Int64) {
        self.value = value
        self.count = count
    }
}

public nonisolated struct ParquetUniqueValues: Sendable, Equatable {
    public let values: [ParquetUniqueValue]
    /// Zero-based offset in the complete set matching `searchText`.
    public let offset: Int64
    /// Exact number of distinct values matching the request. A bounded page is
    /// returned to Swift, but the logical value set is never capped at the UI's
    /// 500-row page size.
    public let totalValueCount: Int64
    public let isTruncated: Bool
    public let omittedOversizedValueCount: Int64

    public var hasMore: Bool {
        offset + Int64(values.count) < totalValueCount
    }

    public var nextOffset: Int64? {
        hasMore ? offset + Int64(values.count) : nil
    }

    public init(
        values: [ParquetUniqueValue],
        offset: Int64 = 0,
        totalValueCount: Int64? = nil,
        isTruncated: Bool,
        omittedOversizedValueCount: Int64
    ) {
        self.values = values
        self.offset = offset
        self.totalValueCount = totalValueCount ?? Int64(values.count + (isTruncated ? 1 : 0))
        self.isTruncated = isTruncated
        self.omittedOversizedValueCount = omittedOversizedValueCount
    }
}

public nonisolated struct ParquetFrequentValue: Sendable, Equatable {
    public let value: ParquetFilterValue
    public let count: Int64

    public init(value: ParquetFilterValue, count: Int64) {
        self.value = value
        self.count = count
    }
}

public nonisolated struct ParquetColumnSummary: Sendable, Equatable {
    public let column: ParquetColumn
    public let rowCount: Int64
    public let nullCount: Int64
    public let approximateDistinctCount: Int64
    public let minimum: String?
    public let maximum: String?
    public let frequentValues: [ParquetFrequentValue]

    public init(
        column: ParquetColumn,
        rowCount: Int64,
        nullCount: Int64,
        approximateDistinctCount: Int64,
        minimum: String?,
        maximum: String?,
        frequentValues: [ParquetFrequentValue]
    ) {
        self.column = column
        self.rowCount = rowCount
        self.nullCount = nullCount
        self.approximateDistinctCount = approximateDistinctCount
        self.minimum = minimum
        self.maximum = maximum
        self.frequentValues = frequentValues
    }
}

/// Query surface shared by file-backed Parquet and explicitly resident CSV
/// tables. The UI owns service replacement; each actor owns query
/// serialization, cancellation, and connection lifetime.
public protocol TabularQueryService: Actor {
    nonisolated var sourceFileState: ExternalFileState { get }

    func open() async throws -> ParquetMetadata
    func page(
        offset: Int64,
        limit: Int,
        query: ParquetTableQuery
    ) async throws -> ParquetPage
    func forEachExportRow(
        query: ParquetTableQuery,
        selectedRows: IndexSet?,
        consume: @escaping @Sendable (Int64, [String?]) throws -> Void
    ) async throws -> Int64
    func uniqueValues(
        forColumn columnIndex: Int,
        query: ParquetTableQuery,
        searchText: String,
        searchIsCaseSensitive: Bool,
        offset: Int64,
        limit requestedLimit: Int?
    ) async throws -> ParquetUniqueValues
    func columnSummary(
        forColumn columnIndex: Int,
        query: ParquetTableQuery
    ) async throws -> ParquetColumnSummary
    func structuredCellDetail(
        sourceRowOrdinal: Int64,
        column columnIndex: Int
    ) async throws -> ParquetStructuredCellDetail
    func cellDetail(
        sourceRowOrdinal: Int64,
        column columnIndex: Int
    ) async throws -> TabularCellDetail
    func close() async
    nonisolated func cancelCurrentQuery()
}

public extension TabularQueryService {
    /// The value picker searches case-insensitively unless explicitly asked
    /// otherwise. Keep that convenience on the shared existential surface.
    func uniqueValues(
        forColumn columnIndex: Int,
        query: ParquetTableQuery,
        searchText: String,
        offset: Int64,
        limit requestedLimit: Int?
    ) async throws -> ParquetUniqueValues {
        try await uniqueValues(
            forColumn: columnIndex,
            query: query,
            searchText: searchText,
            searchIsCaseSensitive: false,
            offset: offset,
            limit: requestedLimit
        )
    }
}

/// One serial DuckDB connection per open Parquet document. Queries never copy
/// the source into a database: DuckDB scans the selected file directly with
/// projection/filter pushdown and every returned result is hard-capped.
public actor ParquetQueryService: TabularQueryService {
    public struct Limits: Sendable, Equatable {
        public static let maximumPhysicalColumns = 4_096
        public static let maximumSchemaFieldUTF8Bytes = 65_536
        public static let maximumAggregateSchemaUTF8Bytes = 4 << 20
        public static let maximumAggregateFilterBytes = 4 << 20
        public static let maximumAggregateSelectedValues = 5_000
        public static let maximumAggregateFacetUTF8Bytes = 32 << 20
        /// A detail is fetched only after explicit expansion. Sixteen UI
        /// expansions therefore retain at most 1 MiB of source JSON before
        /// bounded pretty-formatting overhead.
        public static let maximumStructuredDetailCharacters = 65_536
        public let maximumPresentedColumns: Int
        public let maximumPageRows: Int
        public let maximumCellCharacters: Int
        public let maximumPageCharacters: Int
        public let maximumUniqueValues: Int
        public let maximumSelectedValuesPerColumn: Int
        public let maximumFilterValueCharacters: Int
        public let maximumUniqueValueCacheBytes: Int

        public init(
            maximumPresentedColumns: Int = 256,
            maximumPageRows: Int = 128,
            maximumCellCharacters: Int = 4_096,
            maximumPageCharacters: Int = 4_194_304,
            maximumUniqueValues: Int = 500,
            maximumSelectedValuesPerColumn: Int = 500,
            maximumFilterValueCharacters: Int = 16_384,
            maximumUniqueValueCacheBytes: Int = 16 << 20
        ) {
            self.maximumPresentedColumns = min(1_024, max(1, maximumPresentedColumns))
            self.maximumPageRows = min(512, max(1, maximumPageRows))
            self.maximumCellCharacters = min(65_536, max(64, maximumCellCharacters))
            self.maximumPageCharacters = max(
                self.maximumPresentedColumns * self.maximumPageRows,
                min(16_777_216, maximumPageCharacters)
            )
            self.maximumSelectedValuesPerColumn = min(
                5_000,
                max(1, maximumSelectedValuesPerColumn)
            )
            self.maximumFilterValueCharacters = min(
                1_048_576,
                max(64, maximumFilterValueCharacters)
            )
            // A facet result is retained as one array. Couple its row and
            // value-size limits so custom limits cannot request gigabytes of
            // strings. Four UTF-8 bytes per scalar is the conservative bound.
            let maximumFacetValuesForValueSize = max(
                1,
                Limits.maximumAggregateFacetUTF8Bytes
                    / (self.maximumFilterValueCharacters * 4)
            )
            self.maximumUniqueValues = min(
                5_000,
                max(1, maximumUniqueValues),
                maximumFacetValuesForValueSize
            )
            self.maximumUniqueValueCacheBytes = min(
                64 << 20,
                max(1, maximumUniqueValueCacheBytes)
            )
        }

        public static let `default` = Limits()
    }

    public static let requiredDuckDBVersion = "v1.4.5"

    /// Exact path revision pinned synchronously by `init`. Reload coordination
    /// uses this nonisolated value so the external-file monitor can never
    /// acknowledge a newer pathname than DuckDB is actually presenting.
    public nonisolated let sourceFileState: ExternalFileState

    private struct UniqueValuesCacheKey: Hashable {
        let sourceRevision: PinnedParquetSource.Revision
        let column: Int
        let filters: [ParquetColumnFilter]
        let searchText: String
        let searchIsCaseSensitive: Bool
        let offset: Int64
        let limit: Int

        var retainedByteCost: Int {
            var cost = 192 + searchText.utf8.count
            for filter in filters {
                cost += 96 + filter.containsText.utf8.count
                for value in filter.selectedValues {
                    cost += 32
                    if case let .text(text) = value { cost += text.utf8.count }
                }
            }
            return cost
        }
    }

    private struct UniqueValuesCacheEntry {
        let result: ParquetUniqueValues
        let retainedByteCost: Int
        var lastAccess: UInt64
    }

    /// A stable descriptor records the selected inode and validates its
    /// envelope without copying a multi-GB source. DuckDB must receive the
    /// ordinary filesystem path: on macOS, scanning `/dev/fd/N` makes its
    /// Parquet reader treat the source as a single-reader stream and silently
    /// collapses otherwise parallel filters to one worker. Every query checks
    /// both the descriptor and pathname revision before and after execution,
    /// so a replacement can never publish rows from a different file.
    private let pinnedSource: PinnedParquetSource
    private let limits: Limits
    private let runtime: DuckDBDynamicAPI
    private let interruptHandle: ParquetInterruptHandle
    private let connectionStorage: DuckDBConnectionStorage
    private let securityScope: SecurityScopedAccess
    private let queryExecutor = DuckDBSerialExecutor()
    private let temporaryDirectory: URL
    private var allColumnsStorage: [ParquetColumn] = []
    private var metadataStorage: ParquetMetadata?
    private var countCache: [ParquetTableQuery: Int64] = [:]
    private var uniqueValuesCache: [UniqueValuesCacheKey: UniqueValuesCacheEntry] = [:]
    private var uniqueValuesCacheByteCost = 0
    private var uniqueValuesCacheAccess: UInt64 = 0
    private var uniqueValuesCacheGeneration: UInt64 = 0
    #if DEBUG || LIGHTXT_PACKAGE_TESTING
    private var executedQueryCount = 0
    private var uniqueValuesCacheHitCount = 0
    private var uniqueValuesCacheMissCount = 0
    #endif
    #if LIGHTXT_PACKAGE_TESTING
    private var testingExecutedSQL: [String] = []
    #endif
    private var isClosed = false

    public init(
        url: URL,
        limits: Limits = .default,
        libraryURL: URL? = nil
    ) throws {
        let standardized = url.standardizedFileURL
        self.limits = limits
        let securityScope = SecurityScopedAccess(url: standardized)
        self.securityScope = securityScope
        var openedSource: PinnedParquetSource?
        do {
            let pinnedSource = try PinnedParquetSource(url: standardized)
            openedSource = pinnedSource
            let runtime = try DuckDBDynamicAPI(libraryURL: libraryURL)
            self.pinnedSource = pinnedSource
            self.sourceFileState = pinnedSource.externalFileState
            self.runtime = runtime
            self.interruptHandle = ParquetInterruptHandle(runtime: runtime)
            self.connectionStorage = DuckDBConnectionStorage(runtime: runtime)
            self.temporaryDirectory = try Self.makeTemporaryDirectory()
        } catch {
            openedSource?.close()
            securityScope.stop()
            throw error
        }
    }

    deinit {
        pinnedSource.close()
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    public func open() async throws -> ParquetMetadata {
        if let metadataStorage { return metadataStorage }
        try ensureOpen()
        try pinnedSource.validateParquetEnvelope()
        try initializeDatabase()

        let schema = try await describeColumns()
        guard !schema.isEmpty else {
            throw ParquetQueryError.malformedFile("The file contains no readable columns.")
        }
        guard schema.count <= Limits.maximumPhysicalColumns else {
            throw ParquetQueryError.malformedFile(
                "Its schema has more than \(Limits.maximumPhysicalColumns.formatted()) columns."
            )
        }
        allColumnsStorage = schema
        let visibleColumns = Array(schema.prefix(limits.maximumPresentedColumns))
        let rowCount = try await countRows(query: ParquetTableQuery())
        let metadata = ParquetMetadata(
            columns: visibleColumns,
            totalColumnCount: schema.count,
            rowCount: rowCount,
            fileSize: pinnedSource.revision.fileSize,
            engineVersion: runtime.version,
            allColumns: schema
        )
        metadataStorage = metadata
        countCache[ParquetTableQuery()] = rowCount
        return metadata
    }

    public func forEachExportRow(
        query: ParquetTableQuery,
        selectedRows: IndexSet?,
        consume: @escaping @Sendable (Int64, [String?]) throws -> Void
    ) async throws -> Int64 {
        let metadata = try await open()
        try validate(query: query, columns: metadata.allColumns)
        let columns = try query.projectedColumns(in: metadata)
        let projection = columns.map { "CAST(\(internalIdentifier(for: $0.index)) AS VARCHAR)" }.joined(separator: ", ")
        var bindings: [DuckDBBinding] = [.text(pinnedSource.queryPath)]
        let predicates = buildWhereClause(query.filters, columns: metadata.allColumns, bindings: &bindings)
        let order = buildOrderClause(query.sort, columns: metadata.allColumns)
        var sql = "SELECT \(projection) \(sourceClause()) \(predicates) \(order)"
        if let selectedRows {
            guard let first = selectedRows.first, let last = selectedRows.last else { return 0 }
            sql += " LIMIT ? OFFSET ?"
            bindings.append(.int64(Int64(last - first) + 1))
            bindings.append(.int64(Int64(first)))
        }
        let statement = sql
        let parameters = bindings
        return try await performQuery(sql: statement) { runtime, connection, cancelled in
            try runtime.streamRows(
                connection: connection, sql: statement, bindings: parameters,
                selectedRows: selectedRows, cancelled: cancelled, consume: consume
            )
        }
    }

    /// Group before converting to text so Parquet decimals, big integers, and
    /// NULLs keep their native DuckDB semantics. Only grouped rows cross the bridge.
    func pivot(filters: [ParquetColumnFilter], dimensions: [Int], metrics: [PivotMetric]) async throws -> CSVPivotResult {
        let metadata = try await open()
        try validate(query: .init(filters: filters), columns: metadata.allColumns)
        guard dimensions.count <= 2, Set(dimensions).count == dimensions.count,
              (1...8).contains(metrics.count) else {
            throw CSVAnalysisError("Choose up to two different dimensions and one to eight metrics.")
        }
        let fields = dimensions + metrics.filter { $0.operation != .rows }.map(\.field)
        for index in fields where !metadata.allColumns.indices.contains(index) {
            throw ParquetQueryError.invalidColumn(index)
        }
        let keys = dimensions.map { internalIdentifier(for: $0) }
        let measures = try metrics.map { metric -> String in
            let function: String
            switch metric.operation {
            case .rows: return "count(*)"
            case .count: function = "count"
            case .sum: function = "sum"
            case .average: function = "avg"
            case .min: function = "min"
            case .max: function = "max"
            }
            let column = metadata.allColumns[metric.field]
            guard metric.operation == .count || column.isNumeric else {
                throw CSVAnalysisError("Choose a numeric Parquet column for \(metric.operation.rawValue). \(column.name) has type \(column.typeName).")
            }
            return "\(function)(\(internalIdentifier(for: metric.field)))"
        }
        var bindings: [DuckDBBinding] = [.text(pinnedSource.queryPath)]
        let predicates = buildWhereClause(filters, columns: metadata.allColumns, bindings: &bindings)
        let projection = (keys + measures + ["count(*)"]).map { "CAST(\($0) AS VARCHAR)" }.joined(separator: ", ")
        let group = keys.isEmpty ? "" : "GROUP BY " + keys.joined(separator: ", ")
        let sql = "SELECT \(projection) \(sourceClause()) \(predicates) \(group) LIMIT 10001"
        let parameters = bindings
        return try await performQuery(sql: sql) { runtime, connection, cancelled in
            var rows: [PivotRow] = []
            var seen = Set<[String]>()
            var labelBytes = 0
            var recordCount: Int64 = 0
            _ = try runtime.streamRows(connection: connection, sql: sql, bindings: parameters,
                                       selectedRows: nil, cancelled: cancelled) { _, values in
                let labels = values.prefix(keys.count).map { value -> String in
                    guard let value else { return "NULL" }
                    // A literal label named NULL must remain distinct from SQL NULL.
                    return value == "NULL" || value == "(empty)" || value.hasPrefix("\\") ? "\\" + value : value
                }
                labelBytes += labels.reduce(0) { $0 + $1.utf8.count }
                guard rows.count < 10_000, labelBytes <= 16 << 20 else {
                    throw CSVAnalysisError("This pivot exceeds 10,000 groups or 16 MB of labels. Filter the table or choose a dimension with fewer distinct values.")
                }
                guard seen.insert(labels).inserted, let countText = values.last ?? nil, let count = Int64(countText) else {
                    throw CSVAnalysisError("These Parquet groups cannot be represented as distinct labels.")
                }
                recordCount += count
                let totals = Array(values.dropFirst(keys.count).dropLast())
                let chartValues = totals.map { value -> Double? in
                    guard let value, let number = Double(value), number.isFinite else { return nil }
                    return number
                }
                rows.append(PivotRow(dimensions: labels, values: chartValues, displayValues: totals))
            }
            rows.sort { $0.dimensions.lexicographicallyPrecedes($1.dimensions) { a, b in
                let order = a.localizedStandardCompare(b)
                return order == .orderedSame ? a < b : order == .orderedAscending
            } }
            return CSVPivotResult(recordCount: recordCount, rows: rows)
        }
    }

    public func page(
        offset: Int64,
        limit: Int,
        query: ParquetTableQuery = ParquetTableQuery()
    ) async throws -> ParquetPage {
        let metadata = try await open()
        guard offset >= 0, limit > 0, limit <= limits.maximumPageRows else {
            throw ParquetQueryError.invalidPage(offset: offset, limit: limit)
        }
        let columns = try query.projectedColumns(in: metadata)
        try validate(query: query, columns: metadata.allColumns)
        // Sort never changes the count, so all sort variants share the same
        // filter-count entry. Keep counting separate from paging: attaching a
        // global COUNT(*) OVER() to the first filtered page turns DuckDB's
        // otherwise parallel, early-terminating Parquet scan into a blocking
        // window pipeline and forces every matching row through all visible
        // display projections before LIMIT can apply.
        let countKey = ParquetTableQuery(filters: query.filters)
        let total: Int64
        if let cachedTotal = countCache[countKey] {
            total = cachedTotal
        } else {
            total = try await countRows(query: countKey)
            storeCount(total, for: countKey)
        }
        if offset >= total {
            return ParquetPage(
                offset: offset,
                totalRowCount: total,
                sourceRowOrdinals: [],
                rows: []
            )
        }

        let boundedLimit = min(limit, limits.maximumPageRows)
        let cellBudgetDivisor = max(1, boundedLimit * max(1, columns.count))
        let cellCharacterLimit = min(
            limits.maximumCellCharacters,
            max(0, (limits.maximumPageCharacters / cellBudgetDivisor) - 1)
        )
        let valueProjection = columns.map { column in
            displayProjection(column: column, characterLimit: cellCharacterLimit)
        }.joined(separator: ", ")
        let rowIdentifier = Self.quoteIdentifier(Self.rowOrdinalAlias)
        let projection = "\(rowIdentifier)::BIGINT AS \(Self.quoteIdentifier("__lightxt_result_row")), \(valueProjection)"
        var bindings: [DuckDBBinding] = [.text(pinnedSource.queryPath)]
        let whereClause = buildWhereClause(
            query.filters,
            columns: metadata.allColumns,
            bindings: &bindings
        )
        let orderClause = buildOrderClause(query.sort, columns: metadata.allColumns)
        let sql: String
        if query.filters.isEmpty && query.sort == nil {
            bindings.append(.int64(offset))
            bindings.append(.int64(Int64(boundedLimit)))
            sql = """
                SELECT \(projection)
                \(sourceClause())
                WHERE \(rowIdentifier) >= ?
                ORDER BY \(rowIdentifier) ASC
                LIMIT ?
                """
        } else {
            bindings.append(.int64(Int64(boundedLimit)))
            bindings.append(.int64(offset))
            sql = """
                SELECT \(projection)
                \(sourceClause())
                \(whereClause)
                \(orderClause)
                LIMIT ? OFFSET ?
                """
        }
        let result = try await execute(sql: sql, bindings: bindings)
        var rows: [[ParquetCell]] = []
        var sourceRowOrdinals: [Int64] = []
        rows.reserveCapacity(result.rowCount)
        sourceRowOrdinals.reserveCapacity(result.rowCount)
        for row in 0..<result.rowCount {
            guard let sourceRowOrdinal = result.int64(column: 0, row: row) else {
                throw ParquetQueryError.queryFailed("A Parquet row had no stable source position.")
            }
            sourceRowOrdinals.append(sourceRowOrdinal)
            var values: [ParquetCell] = []
            values.reserveCapacity(columns.count)
            for column in 0..<columns.count {
                let valueColumn = 1 + column * 2
                let truncationColumn = valueColumn + 1
                guard let value = result.hexDecodedString(column: valueColumn, row: row) else {
                    values.append(ParquetCell(value: nil, isTruncated: false))
                    continue
                }
                let truncated = (result.int64(column: truncationColumn, row: row) ?? 0) != 0
                values.append(ParquetCell(
                    value: truncated ? value + "…" : value,
                    isTruncated: truncated
                ))
            }
            rows.append(values)
        }
        return ParquetPage(
            offset: offset,
            totalRowCount: total,
            sourceRowOrdinals: sourceRowOrdinals,
            rows: rows
        )
    }

    /// Fetches one bounded, canonical JSON representation for an explicitly
    /// expanded nested cell. This never widens a page projection or retains a
    /// full Parquet row, and the stable source ordinal prevents filtered/sorted
    /// offsets from being confused across page requests.
    public func structuredCellDetail(
        sourceRowOrdinal: Int64,
        column columnIndex: Int
    ) async throws -> ParquetStructuredCellDetail {
        let metadata = try await open()
        guard sourceRowOrdinal >= 0 else {
            throw ParquetQueryError.queryFailed("The Parquet source row is invalid.")
        }
        guard metadata.allColumns.indices.contains(columnIndex) else {
            throw ParquetQueryError.invalidColumn(columnIndex)
        }
        let column = metadata.allColumns[columnIndex]
        guard column.isStructured else {
            throw ParquetQueryError.queryFailed("The selected Parquet value is not structured.")
        }
        let identifier = internalIdentifier(for: columnIndex)
        let rowIdentifier = Self.quoteIdentifier(Self.rowOrdinalAlias)
        let characterLimit = Limits.maximumStructuredDetailCharacters
        let json = "TRY_CAST(to_json(\(identifier)) AS VARCHAR)"
        let sql = """
            SELECT CASE WHEN \(identifier) IS NULL THEN NULL
                        WHEN length(\(json)) > \(characterLimit)
                        THEN hex(encode(left(\(json), \(characterLimit))))
                        ELSE hex(encode(\(json)))
                   END AS structured_json,
                   CASE WHEN \(identifier) IS NOT NULL AND length(\(json)) > \(characterLimit)
                        THEN 1::BIGINT ELSE 0::BIGINT
                   END AS is_truncated
            \(sourceClause())
            WHERE \(rowIdentifier) = ?
            LIMIT 1
            """
        let result = try await execute(
            sql: sql,
            bindings: [.text(pinnedSource.queryPath), .int64(sourceRowOrdinal)]
        )
        guard result.rowCount == 1 else {
            throw ParquetQueryError.queryFailed("The Parquet source row is no longer available.")
        }
        return ParquetStructuredCellDetail(
            sourceRowOrdinal: sourceRowOrdinal,
            column: columnIndex,
            json: result.hexDecodedString(column: 0, row: 0),
            isTruncated: (result.int64(column: 1, row: 0) ?? 0) != 0
        )
    }

    /// A larger, still bounded value for the read-only cell inspector. The
    /// physical row identity remains valid under filtering and sorting.
    public func cellDetail(
        sourceRowOrdinal: Int64,
        column columnIndex: Int
    ) async throws -> TabularCellDetail {
        let metadata = try await open()
        guard sourceRowOrdinal >= 0 else {
            throw ParquetQueryError.queryFailed("The Parquet source row is invalid.")
        }
        guard metadata.allColumns.indices.contains(columnIndex) else {
            throw ParquetQueryError.invalidColumn(columnIndex)
        }
        let identifier = internalIdentifier(for: columnIndex)
        let value = metadata.allColumns[columnIndex].isStructured
            ? "TRY_CAST(to_json(\(identifier)) AS VARCHAR)"
            : "TRY_CAST(\(identifier) AS VARCHAR)"
        let limit = Limits.maximumStructuredDetailCharacters
        let sql = """
            SELECT hex(encode(left(\(value), \(limit)))) AS cell_value,
                   CASE WHEN length(\(value)) > \(limit) THEN 1::BIGINT ELSE 0::BIGINT END
            \(sourceClause())
            WHERE \(Self.quoteIdentifier(Self.rowOrdinalAlias)) = ?
            LIMIT 1
            """
        let result = try await execute(
            sql: sql,
            bindings: [.text(pinnedSource.queryPath), .int64(sourceRowOrdinal)]
        )
        guard result.rowCount == 1 else {
            throw ParquetQueryError.queryFailed("The Parquet source row is no longer available.")
        }
        return TabularCellDetail(
            value: result.hexDecodedString(column: 0, row: 0),
            isTruncated: (result.int64(column: 1, row: 0) ?? 0) != 0
        )
    }

    public func uniqueValues(
        forColumn columnIndex: Int,
        query: ParquetTableQuery = ParquetTableQuery(),
        searchText: String = "",
        searchIsCaseSensitive: Bool = false,
        offset: Int64 = 0,
        limit requestedLimit: Int? = nil
    ) async throws -> ParquetUniqueValues {
        let metadata = try await open()
        guard metadata.allColumns.indices.contains(columnIndex) else {
            throw ParquetQueryError.invalidColumn(columnIndex)
        }
        let limit = requestedLimit ?? limits.maximumUniqueValues
        guard offset >= 0, limit > 0, limit <= limits.maximumUniqueValues else {
            throw ParquetQueryError.invalidPage(offset: offset, limit: limit)
        }
        guard searchText.utf8.count <= limits.maximumFilterValueCharacters else {
            throw ParquetQueryError.invalidFilter("Unique-value search text exceeds the supported length.")
        }
        // Match the CSV facet model: a column's value choices are calculated
        // under every other active filter, never narrowed by their own current
        // checkbox/contains state.
        let remainingFilters = query.filters.filter { $0.column != columnIndex }
        try validate(query: ParquetTableQuery(filters: remainingFilters), columns: metadata.allColumns)
        let key = UniqueValuesCacheKey(
            sourceRevision: pinnedSource.revision,
            column: columnIndex,
            filters: remainingFilters,
            searchText: searchText,
            searchIsCaseSensitive: searchIsCaseSensitive,
            offset: offset,
            limit: limit
        )
        if let cached = cachedUniqueValues(for: key) {
            #if DEBUG || LIGHTXT_PACKAGE_TESTING
            uniqueValuesCacheHitCount += 1
            #endif
            return cached
        }
        #if DEBUG || LIGHTXT_PACKAGE_TESTING
        uniqueValuesCacheMissCount += 1
        #endif
        let cacheGeneration = uniqueValuesCacheGeneration
        let result = try await queryUniqueValues(
            forColumn: columnIndex,
            filters: remainingFilters,
            columns: metadata.allColumns,
            searchText: searchText,
            searchIsCaseSensitive: searchIsCaseSensitive,
            offset: offset,
            limit: limit
        )
        try ensureOpen()
        guard cacheGeneration == uniqueValuesCacheGeneration else { return result }
        cache(result, for: key)
        return result
    }

    private func queryUniqueValues(
        forColumn columnIndex: Int,
        filters: [ParquetColumnFilter],
        columns: [ParquetColumn],
        searchText: String = "",
        searchIsCaseSensitive: Bool = false,
        offset: Int64 = 0,
        limit: Int
    ) async throws -> ParquetUniqueValues {
        let identifier = internalIdentifier(for: columnIndex)
        let text = "TRY_CAST(\(identifier) AS VARCHAR)"
        var bindings: [DuckDBBinding] = [.text(pinnedSource.queryPath)]
        let whereClause = buildWhereClause(
            filters,
            columns: columns,
            bindings: &bindings
        )
        let nullKind = searchText.isEmpty ? "0" : "3"
        let searchPredicate: String
        if searchText.isEmpty {
            searchPredicate = "TRUE"
        } else if searchIsCaseSensitive {
            searchPredicate = "contains(value_text, ?)"
            bindings.append(.text(searchText))
        } else {
            searchPredicate = "contains(lower(value_text), lower(?))"
            bindings.append(.text(searchText))
        }
        bindings.append(.int64(Int64(limit)))
        bindings.append(.int64(offset))

        // Classify before grouping so every nonmatching or oversized value is
        // collapsed into one aggregate row. Search therefore remains fast for
        // high-cardinality columns and only a bounded page crosses the C API.
        // The stats row makes an empty or out-of-range page self-describing,
        // avoiding a second COUNT scan.
        let sql = """
            WITH projected AS (
                SELECT \(identifier) IS NULL AS value_is_null,
                       \(text) AS value_text
                \(sourceClause())
                \(whereClause)
            ), classified_kind AS (
                SELECT value_text,
                       CASE WHEN value_is_null THEN \(nullKind)::BIGINT
                            WHEN octet_length(encode(value_text)) > \(limits.maximumFilterValueCharacters)
                            THEN 2::BIGINT
                            WHEN \(searchPredicate) THEN 1::BIGINT
                            ELSE 3::BIGINT
                       END AS value_kind
                FROM projected
            ), grouped AS (
                SELECT value_kind,
                       CASE WHEN value_kind = 1 THEN value_text ELSE NULL END AS value_text,
                       COUNT(*)::BIGINT AS frequency
                FROM classified_kind
                GROUP BY 1, 2
            ), stats AS (
                SELECT COALESCE(SUM(CASE WHEN value_kind IN (0, 1) THEN 1 ELSE 0 END), 0)::BIGINT
                           AS total_value_count,
                       COALESCE(SUM(CASE WHEN value_kind = 2 THEN frequency ELSE 0 END), 0)::BIGINT
                           AS oversized_row_count
                FROM grouped
            ), paged AS (
                SELECT CASE WHEN value_kind = 0 THEN NULL ELSE hex(encode(value_text)) END AS value,
                       frequency
                FROM grouped
                WHERE value_kind IN (0, 1)
                ORDER BY frequency DESC, value ASC NULLS FIRST
                LIMIT ? OFFSET ?
            )
            SELECT 0::BIGINT AS result_kind,
                   paged.value,
                   paged.frequency,
                   stats.total_value_count,
                   stats.oversized_row_count
            FROM paged CROSS JOIN stats
            UNION ALL
            SELECT 1::BIGINT AS result_kind,
                   NULL::VARCHAR AS value,
                   0::BIGINT AS frequency,
                   stats.total_value_count,
                   stats.oversized_row_count
            FROM stats
            ORDER BY result_kind ASC, frequency DESC, value ASC NULLS FIRST
            """
        let result = try await execute(sql: sql, bindings: bindings)
        var values: [ParquetUniqueValue] = []
        values.reserveCapacity(min(limit, result.rowCount))
        var totalValueCount: Int64 = 0
        var oversized: Int64 = 0
        for row in 0..<result.rowCount {
            totalValueCount = result.int64(column: 3, row: row) ?? totalValueCount
            oversized = result.int64(column: 4, row: row) ?? oversized
            guard result.int64(column: 0, row: row) == 0 else { continue }
            let value: ParquetFilterValue = result.isNull(column: 1, row: row)
                ? .null
                : .text(result.hexDecodedString(column: 1, row: row) ?? "")
            values.append(ParquetUniqueValue(
                value: value,
                count: result.int64(column: 2, row: row) ?? 0
            ))
        }
        let hasMore = offset + Int64(values.count) < totalValueCount
        return ParquetUniqueValues(
            values: values,
            offset: offset,
            totalValueCount: totalValueCount,
            isTruncated: hasMore,
            omittedOversizedValueCount: oversized
        )
    }

    public func columnSummary(
        forColumn columnIndex: Int,
        query: ParquetTableQuery = ParquetTableQuery()
    ) async throws -> ParquetColumnSummary {
        let metadata = try await open()
        guard metadata.allColumns.indices.contains(columnIndex) else {
            throw ParquetQueryError.invalidColumn(columnIndex)
        }
        try validate(query: query, columns: metadata.allColumns)
        let column = metadata.allColumns[columnIndex]
        let identifier = internalIdentifier(for: columnIndex)
        let text = "TRY_CAST(\(identifier) AS VARCHAR)"
        let extrema: String
        if Self.supportsOrderedExtrema(typeName: column.typeName) {
            extrema = """
                hex(encode(left(TRY_CAST(MIN(\(identifier)) AS VARCHAR), \(limits.maximumCellCharacters)))) AS minimum,
                hex(encode(left(TRY_CAST(MAX(\(identifier)) AS VARCHAR), \(limits.maximumCellCharacters)))) AS maximum
                """
        } else {
            extrema = "NULL::VARCHAR AS minimum, NULL::VARCHAR AS maximum"
        }
        var bindings: [DuckDBBinding] = [.text(pinnedSource.queryPath)]
        let whereClause = buildWhereClause(
            query.filters,
            columns: metadata.allColumns,
            bindings: &bindings
        )
        let sql = """
            SELECT COUNT(*)::BIGINT AS row_count,
                   COUNT(*) FILTER (WHERE \(identifier) IS NULL)::BIGINT AS null_count,
                   COALESCE(approx_count_distinct(\(text)), 0)::BIGINT AS distinct_count,
                   \(extrema)
            \(sourceClause())
            \(whereClause)
            """
        let result = try await execute(sql: sql, bindings: bindings)
        let unique = try await queryUniqueValues(
            forColumn: columnIndex,
            filters: query.filters,
            columns: metadata.allColumns,
            limit: min(5, limits.maximumUniqueValues)
        )
        return ParquetColumnSummary(
            column: column,
            rowCount: result.int64(column: 0, row: 0) ?? 0,
            nullCount: result.int64(column: 1, row: 0) ?? 0,
            approximateDistinctCount: result.int64(column: 2, row: 0) ?? 0,
            minimum: result.hexDecodedString(column: 3, row: 0),
            maximum: result.hexDecodedString(column: 4, row: 0),
            frequentValues: unique.values.prefix(5).map {
                ParquetFrequentValue(value: $0.value, count: $0.count)
            }
        )
    }

    /// Drops all derived query results while keeping the pinned source and
    /// DuckDB connection open. Reload normally replaces the whole service, but
    /// this hook also makes explicit invalidation safe for future workflows.
    public func invalidateQueryCaches() {
        countCache.removeAll(keepingCapacity: true)
        if let metadataStorage {
            countCache[ParquetTableQuery()] = metadataStorage.rowCount
        }
        clearUniqueValuesCache(keepingCapacity: true)
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        interruptHandle.interrupt()
        await queryExecutor.runWithoutThrowing { [connectionStorage, interruptHandle] in
            // Detach under the interrupt lock before freeing the C handle, so
            // a late nonisolated cancellation can never observe a stale
            // DuckDB connection pointer during actor-continuation handoff.
            interruptHandle.setConnection(nil)
            connectionStorage.close()
        }
        metadataStorage = nil
        allColumnsStorage.removeAll(keepingCapacity: false)
        countCache.removeAll(keepingCapacity: false)
        clearUniqueValuesCache(keepingCapacity: false)
        pinnedSource.close()
        securityScope.stop()
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    public nonisolated func cancelCurrentQuery() {
        interruptHandle.interrupt()
    }

    #if DEBUG || LIGHTXT_PACKAGE_TESTING
    struct TestingUniqueValuesCacheSnapshot: Sendable, Equatable {
        let entryCount: Int
        let retainedByteCost: Int
        let maximumByteCost: Int
        let hitCount: Int
        let missCount: Int
        let executedQueryCount: Int
    }

    func testingUniqueValuesCacheSnapshot() -> TestingUniqueValuesCacheSnapshot {
        TestingUniqueValuesCacheSnapshot(
            entryCount: uniqueValuesCache.count,
            retainedByteCost: uniqueValuesCacheByteCost,
            maximumByteCost: limits.maximumUniqueValueCacheBytes,
            hitCount: uniqueValuesCacheHitCount,
            missCount: uniqueValuesCacheMissCount,
            executedQueryCount: executedQueryCount
        )
    }

    /// Test-only probe for the per-document external-access allowlist.
    func testingCanReadParquet(at url: URL) async -> Bool {
        do {
            _ = try await execute(
                sql: "SELECT COUNT(*)::BIGINT FROM read_parquet(?)",
                bindings: [.text(url.standardizedFileURL.path)]
            )
            return true
        } catch {
            return false
        }
    }

    func testingCanExecuteSecurityProbe(_ sql: String) async -> Bool {
        do {
            _ = try await execute(sql: sql, bindings: [])
            return true
        } catch {
            return false
        }
    }

    func testingCanWriteTemporaryProbe() async -> Bool {
        let url = temporaryDirectory.appendingPathComponent("allowed-probe.parquet")
        defer { try? FileManager.default.removeItem(at: url) }
        let sql = "COPY (SELECT 1 AS value) TO \(Self.duckDBStringLiteral(url.path)) (FORMAT PARQUET)"
        return await testingCanExecuteSecurityProbe(sql)
    }

    func testingCreateFacetUTF8BoundaryFixture() async throws -> URL {
        let url = temporaryDirectory.appendingPathComponent("facet-utf8-boundary.parquet")
        let sql = """
            COPY (
                SELECT repeat('雪', 21) AS value
                UNION ALL SELECT repeat('雪', 22)
                UNION ALL SELECT repeat('a', 64)
                UNION ALL SELECT repeat('a', 65)
            ) TO \(Self.duckDBStringLiteral(url.path)) (FORMAT PARQUET)
            """
        _ = try await execute(sql: sql, bindings: [])
        return url
    }

    func testingCancellationOwnershipIsAtomic() -> Bool {
        interruptHandle.testingQueuedCancellationNeverBegins()
            && interruptHandle.testingLateCancellationPreservesNewOwner()
    }

    struct TestingResourceSettings: Sendable, Equatable {
        let threads: Int64
        let memoryLimit: String
    }

    func testingResourceSettings() async throws -> TestingResourceSettings {
        let result = try await execute(
            sql: "SELECT current_setting('threads')::BIGINT, current_setting('memory_limit')::VARCHAR",
            bindings: []
        )
        guard let threads = result.int64(column: 0, row: 0),
              let memoryLimit = result.string(column: 1, row: 0) else {
            throw ParquetQueryError.queryFailed("DuckDB resource settings could not be inspected.")
        }
        return TestingResourceSettings(threads: threads, memoryLimit: memoryLimit)
    }

    func testingSourceQueryPath() -> String {
        pinnedSource.queryPath
    }
    #endif

    #if LIGHTXT_PACKAGE_TESTING
    func testingRecentExecutedSQL() -> [String] {
        testingExecutedSQL
    }
    #endif

    private func cachedUniqueValues(for key: UniqueValuesCacheKey) -> ParquetUniqueValues? {
        guard var entry = uniqueValuesCache[key] else { return nil }
        uniqueValuesCacheAccess &+= 1
        entry.lastAccess = uniqueValuesCacheAccess
        uniqueValuesCache[key] = entry
        return entry.result
    }

    private func cache(_ result: ParquetUniqueValues, for key: UniqueValuesCacheKey) {
        var byteCost = key.retainedByteCost + 128 + result.values.count * 48
        for item in result.values {
            if case let .text(text) = item.value {
                byteCost = Self.saturatedAdd(byteCost, text.utf8.count)
            }
        }
        guard byteCost <= limits.maximumUniqueValueCacheBytes else { return }
        if let existing = uniqueValuesCache.removeValue(forKey: key) {
            uniqueValuesCacheByteCost -= existing.retainedByteCost
        }
        while uniqueValuesCacheByteCost > limits.maximumUniqueValueCacheBytes - byteCost,
              let leastRecent = uniqueValuesCache.min(by: {
                  $0.value.lastAccess < $1.value.lastAccess
              })?.key,
              let removed = uniqueValuesCache.removeValue(forKey: leastRecent) {
            uniqueValuesCacheByteCost -= removed.retainedByteCost
        }
        uniqueValuesCacheAccess &+= 1
        uniqueValuesCache[key] = UniqueValuesCacheEntry(
            result: result,
            retainedByteCost: byteCost,
            lastAccess: uniqueValuesCacheAccess
        )
        uniqueValuesCacheByteCost += byteCost
    }

    private func clearUniqueValuesCache(keepingCapacity: Bool) {
        uniqueValuesCacheGeneration &+= 1
        uniqueValuesCache.removeAll(keepingCapacity: keepingCapacity)
        uniqueValuesCacheByteCost = 0
    }

    private static func saturatedAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : sum
    }

    private func initializeDatabase() throws {
        guard connectionStorage.connection == nil else { return }
        let handles = try runtime.openInMemory(
            options: Self.databaseOptions(temporaryDirectory: temporaryDirectory)
        )
        do {
            // LIST-valued settings are not accepted by duckdb_set_config's
            // scalar C interface. Bootstrap them through trusted, fully escaped
            // statements, then close external access and lock configuration
            // before any selected-file query is prepared.
            _ = try runtime.execute(
                connection: handles.connection,
                sql: "SET allowed_paths = \(Self.duckDBListLiteral([pinnedSource.queryPath]))",
                bindings: []
            )
            _ = try runtime.execute(
                connection: handles.connection,
                sql: "SET allowed_directories = \(Self.duckDBListLiteral([temporaryDirectory.path]))",
                bindings: []
            )
            _ = try runtime.execute(
                connection: handles.connection,
                sql: "SET enable_external_access = false",
                bindings: []
            )
            _ = try runtime.execute(
                connection: handles.connection,
                sql: "SET lock_configuration = true",
                bindings: []
            )
        } catch {
            runtime.disconnect(handles.connection)
            runtime.close(handles.database)
            throw error
        }
        connectionStorage.install(database: handles.database, connection: handles.connection)
        interruptHandle.setConnection(handles.connection)
    }

    private static func databaseOptions(temporaryDirectory: URL) -> [(String, String)] {
        [
            // Keep spill files inside the app's private directory, but leave
            // DuckDB's thread count, memory allowance, and spill allowance at
            // their engine-selected defaults. Result/page limits below bound
            // only what crosses into the UI; they must not constrain execution.
            ("temp_directory", temporaryDirectory.path),
            ("autoload_known_extensions", "false"),
            ("autoinstall_known_extensions", "false"),
            ("allow_community_extensions", "false"),
            ("allow_unsigned_extensions", "false"),
            ("enable_external_access", "true"),
        ]
    }

    #if DEBUG || LIGHTXT_PACKAGE_TESTING
    nonisolated static var testingDatabaseOptionNames: Set<String> {
        Set(databaseOptions(temporaryDirectory: URL(fileURLWithPath: "/private/tmp")).map(\.0))
    }
    #endif

    private func describeColumns() async throws -> [ParquetColumn] {
        // Validate only scalar lengths first. Returning unbounded schema
        // strings from DESCRIBE would otherwise let hostile metadata allocate
        // arbitrarily large DuckDB/Swift result buffers before validation.
        let lengthsSQL = """
            SELECT octet_length(encode(column_name))::BIGINT,
                   octet_length(encode(column_type))::BIGINT
            FROM (DESCRIBE SELECT * FROM read_parquet(?))
            LIMIT \(Limits.maximumPhysicalColumns + 1)
            """
        let lengths = try await execute(
            sql: lengthsSQL,
            bindings: [.text(pinnedSource.queryPath)]
        )
        guard lengths.rowCount <= Limits.maximumPhysicalColumns else {
            throw ParquetQueryError.malformedFile(
                "Its schema has more than \(Limits.maximumPhysicalColumns.formatted()) columns."
            )
        }
        var aggregateSchemaBytes = 0
        for row in 0..<lengths.rowCount {
            let nameBytes = Int(clamping: lengths.int64(column: 0, row: row) ?? 0)
            let typeBytes = Int(clamping: lengths.int64(column: 1, row: row) ?? 0)
            guard nameBytes <= Limits.maximumSchemaFieldUTF8Bytes,
                  typeBytes <= Limits.maximumSchemaFieldUTF8Bytes else {
                throw ParquetQueryError.malformedFile(
                    "A schema name or type exceeds the supported metadata size."
                )
            }
            let (rowBytes, rowOverflow) = nameBytes.addingReportingOverflow(typeBytes)
            let (newAggregate, aggregateOverflow) = aggregateSchemaBytes.addingReportingOverflow(rowBytes)
            guard !rowOverflow, !aggregateOverflow,
                  newAggregate <= Limits.maximumAggregateSchemaUTF8Bytes else {
                throw ParquetQueryError.malformedFile(
                    "Its schema metadata exceeds the supported size."
                )
            }
            aggregateSchemaBytes = newAggregate
        }

        // Repeat the bounds inside the value-producing statement. If the file
        // is replaced between the two snapshots, no newly oversized schema
        // string can cross the C result boundary before the row-count check.
        let sql = """
            WITH described AS (
                SELECT *,
                       octet_length(encode(column_name))::BIGINT AS name_bytes,
                       octet_length(encode(column_type))::BIGINT AS type_bytes
                FROM (DESCRIBE SELECT * FROM read_parquet(?))
            ), bounded AS (
                SELECT *,
                       SUM(name_bytes + type_bytes) OVER () AS total_schema_bytes
                FROM described
            )
            SELECT hex(encode(column_name)),
                   hex(encode(column_type)),
                   hex(encode(\"null\"))
            FROM bounded
            WHERE name_bytes <= \(Limits.maximumSchemaFieldUTF8Bytes)
              AND type_bytes <= \(Limits.maximumSchemaFieldUTF8Bytes)
              AND total_schema_bytes <= \(Limits.maximumAggregateSchemaUTF8Bytes)
            LIMIT \(Limits.maximumPhysicalColumns + 1)
            """
        let result = try await execute(
            sql: sql,
            bindings: [.text(pinnedSource.queryPath)]
        )
        guard result.rowCount == lengths.rowCount else {
            throw ParquetQueryError.malformedFile(
                "Its schema changed while it was being opened."
            )
        }
        var columns: [ParquetColumn] = []
        columns.reserveCapacity(result.rowCount)
        for row in 0..<result.rowCount {
            guard let name = result.hexDecodedString(column: 0, row: row),
                  let typeName = result.hexDecodedString(column: 1, row: row) else { continue }
            let nullableText = result.hexDecodedString(column: 2, row: row) ?? "YES"
            columns.append(ParquetColumn(
                index: columns.count,
                name: name,
                typeName: typeName,
                isNullable: nullableText.caseInsensitiveCompare("NO") != .orderedSame
            ))
        }
        return columns
    }

    private func countRows(query: ParquetTableQuery) async throws -> Int64 {
        let columns = allColumnsStorage
        try validate(query: query, columns: columns)
        var bindings: [DuckDBBinding] = [.text(pinnedSource.queryPath)]
        let whereClause = buildWhereClause(query.filters, columns: columns, bindings: &bindings)
        let sql = "SELECT COUNT(*)::BIGINT \(sourceClause()) \(whereClause)"
        let result = try await execute(
            sql: sql,
            bindings: bindings
        )
        return result.int64(column: 0, row: 0) ?? 0
    }

    private func storeCount(_ count: Int64, for query: ParquetTableQuery) {
        if countCache.count >= 8, countCache[query] == nil {
            countCache.removeAll(keepingCapacity: true)
            if let metadataStorage {
                countCache[ParquetTableQuery()] = metadataStorage.rowCount
            }
        }
        countCache[query] = count
    }

    private func validate(query: ParquetTableQuery, columns: [ParquetColumn]) throws {
        guard query.filters.count <= columns.count else {
            throw ParquetQueryError.invalidFilter("Too many column filters were supplied.")
        }
        guard Set(query.filters.map(\.column)).count == query.filters.count else {
            throw ParquetQueryError.invalidFilter("Each column can have only one filter.")
        }
        guard query.fitsFilterByteBudget else {
            throw ParquetQueryError.invalidFilter("Combined filter text exceeds the supported size.")
        }
        var aggregateSelectedValues = 0
        for filter in query.filters {
            guard columns.indices.contains(filter.column) else {
                throw ParquetQueryError.invalidColumn(filter.column)
            }
            guard filter.containsText.utf8.count <= limits.maximumFilterValueCharacters else {
                throw ParquetQueryError.invalidFilter("Contains text exceeds the supported length.")
            }
            guard filter.selectedValues.count <= limits.maximumSelectedValuesPerColumn else {
                throw ParquetQueryError.invalidFilter("Too many values are selected in one column.")
            }
            aggregateSelectedValues += filter.selectedValues.count
            for value in filter.selectedValues {
                if case let .text(text) = value,
                   text.utf8.count > limits.maximumFilterValueCharacters {
                    throw ParquetQueryError.invalidFilter("A selected value exceeds the supported length.")
                }
            }
        }
        guard aggregateSelectedValues <= Limits.maximumAggregateSelectedValues else {
            throw ParquetQueryError.invalidFilter("Too many values are selected across all columns.")
        }
        if let sort = query.sort, !columns.indices.contains(sort.column) {
            throw ParquetQueryError.invalidColumn(sort.column)
        }
    }

    private func buildWhereClause(
        _ filters: [ParquetColumnFilter],
        columns: [ParquetColumn],
        bindings: inout [DuckDBBinding],
        additionalPredicate: String? = nil
    ) -> String {
        var predicates: [String] = []
        for filter in filters where columns.indices.contains(filter.column) && !filter.isEmpty {
            let identifier = internalIdentifier(for: filter.column)
            let text = "TRY_CAST(\(identifier) AS VARCHAR)"
            if !filter.containsText.isEmpty {
                if filter.containsCaseSensitive {
                    predicates.append("contains(COALESCE(\(text), ''), ?)")
                } else {
                    predicates.append("contains(lower(COALESCE(\(text), '')), lower(?))")
                }
                bindings.append(.text(filter.containsText))
            }
            if !filter.selectedValues.isEmpty {
                var alternatives: [String] = []
                if filter.selectedValues.contains(.null) {
                    alternatives.append("\(identifier) IS NULL")
                }
                for value in filter.selectedValues.compactMap({ value -> String? in
                    guard case let .text(text) = value else { return nil }
                    return text
                }).sorted() {
                    alternatives.append("\(text) = ?")
                    bindings.append(.text(value))
                }
                if !alternatives.isEmpty {
                    predicates.append("(" + alternatives.joined(separator: " OR ") + ")")
                }
            }
        }
        if let additionalPredicate { predicates.append(additionalPredicate) }
        return predicates.isEmpty ? "" : "WHERE " + predicates.joined(separator: " AND ")
    }

    private func buildOrderClause(
        _ sort: ParquetSortDescriptor?,
        columns: [ParquetColumn]
    ) -> String {
        let rowIdentifier = Self.quoteIdentifier(Self.rowOrdinalAlias)
        guard let sort, columns.indices.contains(sort.column) else {
            return "ORDER BY \(rowIdentifier) ASC"
        }
        let identifier = internalIdentifier(for: sort.column)
        let direction = sort.order == .ascending ? "ASC" : "DESC"
        return "ORDER BY \(identifier) \(direction) NULLS LAST, \(rowIdentifier) ASC"
    }

    private func displayProjection(column: ParquetColumn, characterLimit: Int) -> String {
        let identifier = internalIdentifier(for: column.index)
        let outputName = Self.quoteIdentifier(column.name)
        let text = "TRY_CAST(\(identifier) AS VARCHAR)"
        return """
            CASE WHEN \(identifier) IS NULL THEN NULL
                 WHEN length(\(text)) > \(characterLimit)
                 THEN hex(encode(left(\(text), \(characterLimit))))
                 ELSE hex(encode(\(text)))
            END AS \(outputName),
            CASE WHEN \(identifier) IS NOT NULL AND length(\(text)) > \(characterLimit)
                 THEN 1::BIGINT ELSE 0::BIGINT
            END AS \(Self.quoteIdentifier("__lightxt_truncated_\(column.index)"))
            """
    }

    private func sourceClause() -> String {
        let aliases = allColumnsStorage.indices.map(Self.internalColumnAlias)
            + [Self.rowOrdinalAlias]
        let aliasedColumns = aliases.map(Self.quoteIdentifier).joined(separator: ", ")
        if allColumnsStorage.contains(where: {
            $0.name.caseInsensitiveCompare("file_row_number") == .orderedSame
        }) {
            // DuckDB rejects file_row_number=true when the physical schema has
            // that name. Parquet scans preserve file order, so capture it in a
            // window before filters and aliases are applied.
            return "FROM (SELECT *, row_number() OVER () - 1 AS __lightxt_source_row FROM read_parquet(?)) " +
                "AS parquet_source(\(aliasedColumns))"
        }
        return "FROM read_parquet(?, file_row_number = true) AS parquet_source(\(aliasedColumns))"
    }

    private func internalIdentifier(for columnIndex: Int) -> String {
        Self.quoteIdentifier(Self.internalColumnAlias(columnIndex))
    }

    private func requiredConnection() throws -> OpaquePointer {
        try ensureOpen()
        guard let connection = connectionStorage.connection else { throw ParquetQueryError.closed }
        return connection
    }

    private func ensureOpen() throws {
        if Task.isCancelled { throw ParquetQueryError.cancelled }
        if isClosed { throw ParquetQueryError.closed }
    }

    private func execute(sql: String, bindings: [DuckDBBinding]) async throws -> DuckDBResult {
        try await performQuery(sql: sql) { runtime, connection, _ in
            try runtime.execute(connection: connection, sql: sql, bindings: bindings)
        }
    }

    private func performQuery<T: Sendable>(
        sql: String,
        operation: @escaping @Sendable (DuckDBDynamicAPI, OpaquePointer, () -> Bool) throws -> T
    ) async throws -> T {
        try ensureOpen()
        #if DEBUG || LIGHTXT_PACKAGE_TESTING
        executedQueryCount += 1
        #endif
        #if LIGHTXT_PACKAGE_TESTING
        testingExecutedSQL.append(sql)
        if testingExecutedSQL.count > 8 {
            testingExecutedSQL.removeFirst(testingExecutedSQL.count - 8)
        }
        #endif
        _ = try requiredConnection()
        let runtime = runtime
        let executor = queryExecutor
        let connectionStorage = connectionStorage
        let interruptHandle = interruptHandle
        let pinnedSource = pinnedSource
        let requestID = interruptHandle.registerRequest()
        return try await withTaskCancellationHandler {
            let value = try await executor.run {
                guard interruptHandle.beginRequest(requestID) else {
                    throw ParquetQueryError.cancelled
                }
                defer { interruptHandle.finishRequest(requestID) }
                guard let connection = connectionStorage.connection else {
                    throw ParquetQueryError.closed
                }
                guard pinnedSource.matchesOriginalRevision() else {
                    throw ParquetQueryError.sourceChanged
                }
                let result = try operation(runtime, connection) { interruptHandle.isCancelled(requestID) }
                guard pinnedSource.matchesOriginalRevision() else {
                    throw ParquetQueryError.sourceChanged
                }
                return result
            }
            if Task.isCancelled { throw ParquetQueryError.cancelled }
            return value
        } onCancel: {
            interruptHandle.cancelRequest(requestID)
        }
    }

    private static func makeTemporaryDirectory() throws -> URL {
        let fileManager = FileManager.default
        let cacheRoot = try? fileManager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let roots = [cacheRoot, fileManager.temporaryDirectory].compactMap { $0 }
        var lastError: Error?
        for root in roots {
            let directory = root
                .appendingPathComponent("LighTxt", isDirectory: true)
                .appendingPathComponent("ParquetTemp", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try fileManager.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                return directory
            } catch {
                lastError = error
            }
        }
        throw lastError ?? ParquetQueryError.queryFailed("A private temporary directory could not be created.")
    }

    private static func quoteIdentifier(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func duckDBListLiteral(_ values: [String]) -> String {
        "[" + values.map(duckDBStringLiteral).joined(separator: ",") + "]"
    }

    private static func duckDBStringLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    private static func internalColumnAlias(_ index: Int) -> String {
        "__lightxt_parquet_column_\(index)"
    }

    private static func supportsOrderedExtrema(typeName: String) -> Bool {
        let upper = typeName.uppercased()
        let unsupportedPrefixes = ["BLOB", "LIST", "MAP", "STRUCT", "UNION"]
        return !unsupportedPrefixes.contains { upper.hasPrefix($0) }
            && !upper.contains("[]")
    }

    private static let rowOrdinalAlias = "__lightxt_parquet_file_row"

}

/// Owns the exact inode selected by the user for the service lifetime and
/// retains the normal pathname DuckDB needs for parallel Parquet scans. Path
/// and descriptor revisions are compared around every query so replacement or
/// in-place mutation requires an explicit Reload before any new result appears.
private nonisolated final class PinnedParquetSource: @unchecked Sendable {
    struct Revision: Sendable, Hashable {
        let device: UInt64
        let inode: UInt64
        let fileSize: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
    }

    let queryPath: String
    let revision: Revision
    var externalFileState: ExternalFileState {
        ExternalFileState(
            identity: ExternalFileIdentity(device: revision.device, inode: revision.inode),
            byteCount: revision.fileSize,
            modificationTime: ExternalFileModificationTime(
                seconds: revision.modifiedSeconds,
                nanoseconds: revision.modifiedNanoseconds
            )
        )
    }

    private let descriptor: Int32
    private let lock = NSLock()
    private var isClosed = false

    init(url: URL) throws {
        let queryPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let descriptor = Darwin.open(queryPath, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw ParquetQueryError.malformedFile(Self.systemError("The file could not be opened"))
        }
        var information = stat()
        guard Darwin.fstat(descriptor, &information) == 0 else {
            let reason = Self.systemError("The file metadata could not be read")
            Darwin.close(descriptor)
            throw ParquetQueryError.malformedFile(reason)
        }
        self.descriptor = descriptor
        self.queryPath = queryPath
        self.revision = Revision(
            device: UInt64(bitPattern: Int64(information.st_dev)),
            inode: UInt64(information.st_ino),
            fileSize: Int64(information.st_size),
            modifiedSeconds: Int64(information.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(information.st_mtimespec.tv_nsec)
        )
    }

    deinit { close() }

    func validateParquetEnvelope() throws {
        guard revision.fileSize >= 12 else {
            throw ParquetQueryError.malformedFile("The file is too short to contain a Parquet footer.")
        }
        let descriptor: Int32? = lock.withLock { isClosed ? nil : self.descriptor }
        guard let descriptor else { throw ParquetQueryError.closed }
        let first = try read(count: 4, offset: 0, descriptor: descriptor)
        let last = try read(
            count: 4,
            offset: off_t(revision.fileSize - 4),
            descriptor: descriptor
        )
        let magic = Data("PAR1".utf8)
        guard first == magic, last == magic else {
            throw ParquetQueryError.malformedFile("Its PAR1 header or footer marker is missing.")
        }
    }

    func close() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !isClosed else { return false }
            isClosed = true
            return true
        }
        if shouldClose { Darwin.close(descriptor) }
    }

    func matchesOriginalRevision() -> Bool {
        let descriptor: Int32? = lock.withLock { isClosed ? nil : self.descriptor }
        guard let descriptor else { return false }
        var descriptorInformation = stat()
        guard Darwin.fstat(descriptor, &descriptorInformation) == 0,
              revision == Self.revision(from: descriptorInformation) else { return false }
        var pathInformation = stat()
        guard Darwin.lstat(queryPath, &pathInformation) == 0 else { return false }
        return revision == Self.revision(from: pathInformation)
    }

    private func read(count: Int, offset: off_t, descriptor: Int32) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let readCount = bytes.withUnsafeMutableBytes { buffer in
            Darwin.pread(descriptor, buffer.baseAddress, count, offset)
        }
        guard readCount == count else {
            throw ParquetQueryError.malformedFile(Self.systemError("The Parquet envelope could not be read"))
        }
        return Data(bytes)
    }

    private static func systemError(_ prefix: String) -> String {
        "\(prefix). \(String(cString: strerror(errno)))"
    }

    private static func revision(from information: stat) -> Revision {
        Revision(
            device: UInt64(bitPattern: Int64(information.st_dev)),
            inode: UInt64(information.st_ino),
            fileSize: Int64(information.st_size),
            modifiedSeconds: Int64(information.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(information.st_mtimespec.tv_nsec)
        )
    }
}

nonisolated enum DuckDBBinding: Sendable {
    case text(String)
    case int64(Int64)
}

nonisolated final class SecurityScopedAccess: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private var isActive: Bool

    init(url: URL) {
        self.url = url
        self.isActive = url.startAccessingSecurityScopedResource()
    }

    deinit { stop() }

    func stop() {
        let shouldStop = lock.withLock { () -> Bool in
            guard isActive else { return false }
            isActive = false
            return true
        }
        if shouldStop { url.stopAccessingSecurityScopedResource() }
    }
}

private nonisolated final class DuckDBSerialExecutor: @unchecked Sendable {
    private let queue = DispatchQueue(
        label: "com.lightxt.parquet.duckdb-query",
        qos: .userInitiated
    )

    func run<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try operation() })
            }
        }
    }

    func runWithoutThrowing(_ operation: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { continuation in
            queue.async {
                operation()
                continuation.resume()
            }
        }
    }
}

nonisolated final class DuckDBConnectionStorage: @unchecked Sendable {
    private let lock = NSLock()
    private let runtime: DuckDBDynamicAPI
    private var databaseStorage: OpaquePointer?
    private var connectionStorage: OpaquePointer?

    init(runtime: DuckDBDynamicAPI) {
        self.runtime = runtime
    }

    deinit { close() }

    var connection: OpaquePointer? {
        lock.withLock { connectionStorage }
    }

    func install(database: OpaquePointer, connection: OpaquePointer) {
        lock.withLock {
            precondition(databaseStorage == nil && connectionStorage == nil)
            databaseStorage = database
            connectionStorage = connection
        }
    }

    func close() {
        lock.withLock {
            if let connectionStorage { runtime.disconnect(connectionStorage) }
            if let databaseStorage { runtime.close(databaseStorage) }
            connectionStorage = nil
            databaseStorage = nil
        }
    }
}

nonisolated final class ParquetInterruptHandle: @unchecked Sendable {
    private enum RequestState { case queued, active, cancelled }

    private let lock = NSLock()
    private let runtime: DuckDBDynamicAPI
    private var connection: OpaquePointer?
    private var requestStates: [UUID: RequestState] = [:]
    private var activeRequestID: UUID?
    #if DEBUG || LIGHTXT_PACKAGE_TESTING
    private var testingInterruptCount = 0
    #endif

    init(runtime: DuckDBDynamicAPI) {
        self.runtime = runtime
    }

    func setConnection(_ connection: OpaquePointer?) {
        lock.withLock { self.connection = connection }
    }

    func registerRequest() -> UUID {
        lock.withLock {
            let id = UUID()
            requestStates[id] = .queued
            return id
        }
    }

    func beginRequest(_ id: UUID) -> Bool {
        lock.withLock {
            switch requestStates[id] {
            case .queued:
                precondition(activeRequestID == nil, "DuckDB requests must execute serially")
                requestStates[id] = .active
                activeRequestID = id
                return true
            case .cancelled:
                requestStates[id] = nil
                return false
            case .active, .none:
                return false
            }
        }
    }

    func finishRequest(_ id: UUID) {
        lock.withLock {
            if activeRequestID == id { activeRequestID = nil }
            requestStates[id] = nil
        }
    }

    func cancelRequest(_ id: UUID) {
        lock.withLock {
            switch requestStates[id] {
            case .queued:
                requestStates[id] = .cancelled
            case .active:
                requestStates[id] = .cancelled
                if activeRequestID == id, let connection {
                    #if DEBUG || LIGHTXT_PACKAGE_TESTING
                    testingInterruptCount += 1
                    #endif
                    runtime.interrupt(connection)
                }
            case .cancelled, .none:
                break
            }
        }
    }

    func isCancelled(_ id: UUID) -> Bool {
        lock.withLock {
            if case .active = requestStates[id] { return false }
            return true
        }
    }

    func interrupt() {
        lock.withLock {
            if let activeRequestID {
                requestStates[activeRequestID] = .cancelled
            }
            if let connection {
                #if DEBUG || LIGHTXT_PACKAGE_TESTING
                testingInterruptCount += 1
                #endif
                runtime.interrupt(connection)
            }
        }
    }

    #if DEBUG || LIGHTXT_PACKAGE_TESTING
    /// Deterministically exercises the old late-cancellation race: request A
    /// finishes, request B becomes active, then A's cancellation arrives.
    /// Atomic ownership must ensure A cannot interrupt B.
    func testingLateCancellationPreservesNewOwner() -> Bool {
        let first = registerRequest()
        guard beginRequest(first) else { return false }
        finishRequest(first)
        let second = registerRequest()
        guard beginRequest(second) else { return false }
        let interruptsBefore = lock.withLock { testingInterruptCount }
        cancelRequest(first)
        let preserved = lock.withLock {
            activeRequestID == second && testingInterruptCount == interruptsBefore
        }
        finishRequest(second)
        return preserved
    }

    func testingQueuedCancellationNeverBegins() -> Bool {
        let request = registerRequest()
        cancelRequest(request)
        return !beginRequest(request)
    }
    #endif
}

/// Minimal dynamically loaded DuckDB C surface. LighTxt intentionally avoids
/// linking the much older eager Swift wrapper and does not expose SQL to UI.
nonisolated final class DuckDBDynamicAPI: @unchecked Sendable {
    private typealias State = Int32
    private typealias CreateConfig = @convention(c) (UnsafeMutablePointer<OpaquePointer?>?) -> State
    private typealias SetConfig = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> State
    private typealias DestroyConfig = @convention(c) (UnsafeMutablePointer<OpaquePointer?>?) -> Void
    private typealias OpenExt = @convention(c) (
        UnsafePointer<CChar>?, UnsafeMutablePointer<OpaquePointer?>?, OpaquePointer?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
    ) -> State
    private typealias Close = @convention(c) (UnsafeMutablePointer<OpaquePointer?>?) -> Void
    private typealias Connect = @convention(c) (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> State
    private typealias Disconnect = @convention(c) (UnsafeMutablePointer<OpaquePointer?>?) -> Void
    private typealias Interrupt = @convention(c) (OpaquePointer?) -> Void
    private typealias Prepare = @convention(c) (
        OpaquePointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<OpaquePointer?>?
    ) -> State
    private typealias PrepareError = @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>?
    private typealias DestroyPrepare = @convention(c) (UnsafeMutablePointer<OpaquePointer?>?) -> Void
    private typealias BindVarcharLength = @convention(c) (
        OpaquePointer?, UInt64, UnsafePointer<CChar>?, UInt64
    ) -> State
    private typealias BindInt64 = @convention(c) (OpaquePointer?, UInt64, Int64) -> State
    private typealias ExecutePrepared = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> State
    private typealias DestroyResult = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias ResultError = @convention(c) (UnsafeMutableRawPointer?) -> UnsafePointer<CChar>?
    private typealias ColumnCount = @convention(c) (UnsafeMutableRawPointer?) -> UInt64
    private typealias RowCount = @convention(c) (UnsafeMutableRawPointer?) -> UInt64
    private typealias ValueIsNull = @convention(c) (UnsafeMutableRawPointer?, UInt64, UInt64) -> Bool
    private typealias ValueVarchar = @convention(c) (
        UnsafeMutableRawPointer?, UInt64, UInt64
    ) -> UnsafeMutablePointer<CChar>?
    private typealias ValueInt64 = @convention(c) (UnsafeMutableRawPointer?, UInt64, UInt64) -> Int64
    private typealias Free = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias LibraryVersion = @convention(c) () -> UnsafePointer<CChar>?

    private let libraryHandle: UnsafeMutableRawPointer
    private let createConfig: CreateConfig
    private let setConfig: SetConfig
    private let destroyConfig: DestroyConfig
    private let openExt: OpenExt
    private let closeDatabase: Close
    private let connectDatabase: Connect
    private let disconnectDatabase: Disconnect
    private let interruptConnection: Interrupt
    private let prepareQuery: Prepare
    private let prepareError: PrepareError
    private let destroyPrepared: DestroyPrepare
    private let bindVarcharLength: BindVarcharLength
    private let bindInt64: BindInt64
    private let executePrepared: ExecutePrepared
    // DuckDB passes result and string descriptors by value. The vendored C
    // header supplies their actual layouts for both supported architectures.
    private let executeStreaming: ExecutePrepared
    private let fetchChunk: @convention(c) (duckdb_result) -> duckdb_data_chunk?
    private let destroyChunk: @convention(c) (UnsafeMutablePointer<duckdb_data_chunk?>?) -> Void
    private let chunkSize: @convention(c) (duckdb_data_chunk?) -> UInt64
    private let chunkVector: @convention(c) (duckdb_data_chunk?, UInt64) -> duckdb_vector?
    private let vectorData: @convention(c) (duckdb_vector?) -> UnsafeMutableRawPointer?
    private let vectorValidity: @convention(c) (duckdb_vector?) -> UnsafeMutablePointer<UInt64>?
    private let stringData: @convention(c) (UnsafeMutablePointer<duckdb_string_t>?) -> UnsafePointer<CChar>?
    private let stringLength: @convention(c) (duckdb_string_t) -> UInt32
    private let destroyResult: DestroyResult
    private let resultError: ResultError
    private let columnCount: ColumnCount
    private let rowCount: RowCount
    private let valueIsNull: ValueIsNull
    private let valueVarchar: ValueVarchar
    private let valueInt64: ValueInt64
    private let freeValue: Free
    let version: String

    init(libraryURL explicitURL: URL?) throws {
        let libraryURL = try Self.resolveLibraryURL(explicitURL)
        guard let handle = dlopen(libraryURL.path, RTLD_NOW | RTLD_LOCAL) else {
            let reason = dlerror().map { String(cString: $0) } ?? "Unknown dynamic-loader error."
            throw ParquetQueryError.runtimeUnavailable(reason)
        }
        self.libraryHandle = handle
        do {
            self.createConfig = try Self.symbol("duckdb_create_config", in: handle)
            self.setConfig = try Self.symbol("duckdb_set_config", in: handle)
            self.destroyConfig = try Self.symbol("duckdb_destroy_config", in: handle)
            self.openExt = try Self.symbol("duckdb_open_ext", in: handle)
            self.closeDatabase = try Self.symbol("duckdb_close", in: handle)
            self.connectDatabase = try Self.symbol("duckdb_connect", in: handle)
            self.disconnectDatabase = try Self.symbol("duckdb_disconnect", in: handle)
            self.interruptConnection = try Self.symbol("duckdb_interrupt", in: handle)
            self.prepareQuery = try Self.symbol("duckdb_prepare", in: handle)
            self.prepareError = try Self.symbol("duckdb_prepare_error", in: handle)
            self.destroyPrepared = try Self.symbol("duckdb_destroy_prepare", in: handle)
            self.bindVarcharLength = try Self.symbol("duckdb_bind_varchar_length", in: handle)
            self.bindInt64 = try Self.symbol("duckdb_bind_int64", in: handle)
            self.executePrepared = try Self.symbol("duckdb_execute_prepared", in: handle)
            self.executeStreaming = try Self.symbol("duckdb_execute_prepared_streaming", in: handle)
            self.fetchChunk = try Self.symbol("duckdb_fetch_chunk", in: handle)
            self.destroyChunk = try Self.symbol("duckdb_destroy_data_chunk", in: handle)
            self.chunkSize = try Self.symbol("duckdb_data_chunk_get_size", in: handle)
            self.chunkVector = try Self.symbol("duckdb_data_chunk_get_vector", in: handle)
            self.vectorData = try Self.symbol("duckdb_vector_get_data", in: handle)
            self.vectorValidity = try Self.symbol("duckdb_vector_get_validity", in: handle)
            self.stringData = try Self.symbol("duckdb_string_t_data", in: handle)
            self.stringLength = try Self.symbol("duckdb_string_t_length", in: handle)
            self.destroyResult = try Self.symbol("duckdb_destroy_result", in: handle)
            self.resultError = try Self.symbol("duckdb_result_error", in: handle)
            self.columnCount = try Self.symbol("duckdb_column_count", in: handle)
            self.rowCount = try Self.symbol("duckdb_row_count", in: handle)
            self.valueIsNull = try Self.symbol("duckdb_value_is_null", in: handle)
            self.valueVarchar = try Self.symbol("duckdb_value_varchar", in: handle)
            self.valueInt64 = try Self.symbol("duckdb_value_int64", in: handle)
            self.freeValue = try Self.symbol("duckdb_free", in: handle)
            let versionFunction: LibraryVersion = try Self.symbol("duckdb_library_version", in: handle)
            self.version = versionFunction().map { String(cString: $0) } ?? "unknown"
        } catch {
            dlclose(handle)
            throw error
        }
        guard version == ParquetQueryService.requiredDuckDBVersion else {
            dlclose(handle)
            throw ParquetQueryError.incompatibleRuntime(
                expected: ParquetQueryService.requiredDuckDBVersion,
                actual: version
            )
        }
    }

    deinit { dlclose(libraryHandle) }

    func openInMemory(options: [(String, String)]) throws -> (database: OpaquePointer, connection: OpaquePointer) {
        var config: OpaquePointer?
        guard createConfig(&config) == 0, config != nil else {
            throw ParquetQueryError.queryFailed("DuckDB could not create a secure configuration.")
        }
        defer { destroyConfig(&config) }
        for (name, value) in options {
            let state = name.withCString { namePointer in
                value.withCString { valuePointer in
                    setConfig(config, namePointer, valuePointer)
                }
            }
            guard state == 0 else {
                throw ParquetQueryError.queryFailed("DuckDB rejected the \(name) safety setting.")
            }
        }

        var database: OpaquePointer?
        var openError: UnsafeMutablePointer<CChar>?
        let state = openExt(nil, &database, config, &openError)
        defer { if let openError { freeValue(openError) } }
        guard state == 0, let database else {
            let reason = openError.map { String(cString: $0) } ?? "The in-memory database could not be opened."
            throw Self.queryError(reason)
        }
        var connection: OpaquePointer?
        guard connectDatabase(database, &connection) == 0, let connection else {
            var mutableDatabase: OpaquePointer? = database
            closeDatabase(&mutableDatabase)
            throw ParquetQueryError.queryFailed("DuckDB could not create a read-only Parquet connection.")
        }
        return (database, connection)
    }

    func close(_ database: OpaquePointer) {
        var handle: OpaquePointer? = database
        closeDatabase(&handle)
    }

    func disconnect(_ connection: OpaquePointer) {
        var handle: OpaquePointer? = connection
        disconnectDatabase(&handle)
    }

    func interrupt(_ connection: OpaquePointer) {
        interruptConnection(connection)
    }

    func execute(
        connection: OpaquePointer,
        sql: String,
        bindings: [DuckDBBinding]
    ) throws -> DuckDBResult {
        try withPreparedStatement(connection: connection, sql: sql, bindings: bindings) { statement in
            try materialize(statement)
        }
    }

    private func withPreparedStatement<T>(
        connection: OpaquePointer, sql: String, bindings: [DuckDBBinding],
        perform: (OpaquePointer) throws -> T
    ) throws -> T {
        if Task.isCancelled { throw ParquetQueryError.cancelled }
        var statement: OpaquePointer?
        let prepareState = sql.withCString { prepareQuery(connection, $0, &statement) }
        guard prepareState == 0, let statement else {
            let reason = prepareError(statement).map { String(cString: $0) } ?? "The query could not be prepared."
            var failedStatement: OpaquePointer? = statement
            destroyPrepared(&failedStatement)
            throw Self.queryError(reason)
        }
        defer {
            var mutable: OpaquePointer? = statement
            destroyPrepared(&mutable)
        }
        for (offset, binding) in bindings.enumerated() {
            let index = UInt64(offset + 1)
            let state: State
            switch binding {
            case let .text(value):
                state = value.withCString {
                    bindVarcharLength(statement, index, $0, UInt64(value.utf8.count))
                }
            case let .int64(value):
                state = bindInt64(statement, index, value)
            }
            guard state == 0 else {
                throw ParquetQueryError.queryFailed("A safe Parquet query parameter could not be bound.")
            }
        }

        return try perform(statement)
    }

    private func materialize(_ statement: OpaquePointer) throws -> DuckDBResult {
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: DuckDBResult.storageByteCount,
            alignment: MemoryLayout<UInt64>.alignment
        )
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: DuckDBResult.storageByteCount)
        let executeState = executePrepared(statement, storage)
        guard executeState == 0 else {
            let reason = resultError(storage).map { String(cString: $0) } ?? "DuckDB returned an unknown error."
            destroyResult(storage)
            storage.deallocate()
            if Task.isCancelled || reason.localizedCaseInsensitiveContains("interrupt") {
                throw ParquetQueryError.cancelled
            }
            throw Self.queryError(reason)
        }
        return DuckDBResult(
            storage: storage,
            columnCount: Int(columnCount(storage)),
            rowCount: Int(rowCount(storage)),
            isNull: valueIsNull,
            varchar: valueVarchar,
            int64: valueInt64,
            freeValue: freeValue,
            destroy: destroyResult
        )
    }

    func streamRows(
        connection: OpaquePointer, sql: String, bindings: [DuckDBBinding], selectedRows: IndexSet?,
        cancelled: () -> Bool, consume: (Int64, [String?]) throws -> Void
    ) throws -> Int64 {
        try withPreparedStatement(connection: connection, sql: sql, bindings: bindings) { statement in
            var result = duckdb_result()
            defer { destroyResult(&result) }
            guard executeStreaming(statement, &result) == 0 else {
                if cancelled() { throw ParquetQueryError.cancelled }
                throw Self.queryError(resultError(&result).map(String.init(cString:)) ?? "Export query failed.")
            }
            let count = Int(columnCount(&result))
            var displayedRow = selectedRows?.first ?? 0
            var completed: Int64 = 0
            while let next = fetchChunk(result) {
                var chunk: duckdb_data_chunk? = next
                defer { destroyChunk(&chunk) }
                if cancelled() { throw ParquetQueryError.cancelled }
                let vectors = try (0..<count).map { column in
                    guard let vector = chunkVector(next, UInt64(column)),
                          let data = vectorData(vector) else {
                        throw ParquetQueryError.queryFailed("DuckDB returned an incomplete export chunk.")
                    }
                    return (data.assumingMemoryBound(to: duckdb_string_t.self), vectorValidity(vector))
                }
                for row in 0..<Int(chunkSize(next)) {
                    defer { displayedRow += 1 }
                    if let selectedRows, !selectedRows.contains(displayedRow) { continue }
                    if row.isMultiple(of: 64), cancelled() { throw ParquetQueryError.cancelled }
                    let values: [String?] = try vectors.map { values, validity in
                        if let validity, validity[row / 64] & (UInt64(1) << (row % 64)) == 0 { return nil }
                        let value = values.advanced(by: row)
                        let length = Int(stringLength(value.pointee))
                        guard length > 0 else { return "" }
                        guard let bytes = stringData(value) else {
                            throw ParquetQueryError.queryFailed("DuckDB returned an invalid export value.")
                        }
                        let buffer = UnsafeRawBufferPointer(start: bytes, count: length)
                        return String(decoding: buffer, as: UTF8.self)
                    }
                    completed += 1
                    try consume(completed, values)
                }
            }
            if cancelled() { throw ParquetQueryError.cancelled }
            if let message = resultError(&result) { throw Self.queryError(String(cString: message)) }
            if let selectedRows, completed != Int64(selectedRows.count) {
                throw ParquetQueryError.queryFailed("Some selected rows are no longer available.")
            }
            return completed
        }
    }

    /// DuckDB diagnostics can contain several lines of implementation advice
    /// intended for a SQL console. Keep the actionable failure visible in the
    /// compact document status bar without allowing that text to cover the
    /// table, while retaining the full engine defaults for query execution.
    static func queryError(_ reason: String) -> ParquetQueryError {
        let lowercase = reason.lowercased()
        if lowercase.contains("out of memory")
            || lowercase.contains("failed to allocate")
            || lowercase.contains("cannot allocate") {
            return .queryFailed(
                "DuckDB could not obtain enough system memory to complete this query. "
                    + "Close other memory-intensive applications and try again."
            )
        }
        if lowercase.contains("no space left on device")
            || lowercase.contains("failed to offload data block")
            || (lowercase.contains("temporary directory") && lowercase.contains("space")) {
            return .queryFailed(
                "DuckDB could not obtain enough temporary disk space to complete this query. "
                    + "Free disk space and try again."
            )
        }

        let firstDiagnostic = reason
            .components(separatedBy: "\nPossible solutions:")
            .first ?? reason
        let compact = firstDiagnostic
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard !compact.isEmpty else {
            return .queryFailed("DuckDB returned an unknown error.")
        }
        let maximumCharacters = 1_024
        if compact.count > maximumCharacters {
            return .queryFailed(String(compact.prefix(maximumCharacters)) + "…")
        }
        return .queryFailed(compact)
    }

    private static func resolveLibraryURL(_ explicitURL: URL?) throws -> URL {
        let candidates: [URL?] = [
            explicitURL,
            ProcessInfo.processInfo.environment["LIGHTXT_DUCKDB_LIBRARY_PATH"].map {
                URL(fileURLWithPath: $0)
            },
            Bundle.main.privateFrameworksURL?.appendingPathComponent("libduckdb.dylib"),
        ]
        if let url = candidates.compactMap({ $0 }).first(where: {
            FileManager.default.fileExists(atPath: $0.path)
        }) {
            return url
        }
        throw ParquetQueryError.runtimeUnavailable("libduckdb.dylib is missing from the app bundle.")
    }

    private static func symbol<T>(_ name: String, in handle: UnsafeMutableRawPointer) throws -> T {
        let pointer = try rawSymbol(name, in: handle)
        return unsafeBitCast(pointer, to: T.self)
    }

    private static func rawSymbol(
        _ name: String,
        in handle: UnsafeMutableRawPointer
    ) throws -> UnsafeMutableRawPointer {
        guard let pointer = dlsym(handle, name) else {
            throw ParquetQueryError.runtimeUnavailable("The DuckDB symbol \(name) is unavailable.")
        }
        return pointer
    }
}

nonisolated final class DuckDBResult: @unchecked Sendable {
    /// DuckDB 1.4.5's public `duckdb_result` contains three `idx_t` values and
    /// three pointers on every supported 64-bit macOS architecture.
    static let storageByteCount = MemoryLayout<duckdb_result>.stride

    fileprivate typealias IsNull = @convention(c) (UnsafeMutableRawPointer?, UInt64, UInt64) -> Bool
    fileprivate typealias Varchar = @convention(c) (
        UnsafeMutableRawPointer?, UInt64, UInt64
    ) -> UnsafeMutablePointer<CChar>?
    fileprivate typealias Int64Value = @convention(c) (UnsafeMutableRawPointer?, UInt64, UInt64) -> Int64
    fileprivate typealias Free = @convention(c) (UnsafeMutableRawPointer?) -> Void
    fileprivate typealias Destroy = @convention(c) (UnsafeMutableRawPointer?) -> Void

    private let storage: UnsafeMutableRawPointer
    let columnCount: Int
    let rowCount: Int
    private let nullFunction: IsNull
    private let varcharFunction: Varchar
    private let int64Function: Int64Value
    private let freeFunction: Free
    private let destroyFunction: Destroy

    fileprivate init(
        storage: UnsafeMutableRawPointer,
        columnCount: Int,
        rowCount: Int,
        isNull: @escaping IsNull,
        varchar: @escaping Varchar,
        int64: @escaping Int64Value,
        freeValue: @escaping Free,
        destroy: @escaping Destroy
    ) {
        self.storage = storage
        self.columnCount = columnCount
        self.rowCount = rowCount
        self.nullFunction = isNull
        self.varcharFunction = varchar
        self.int64Function = int64
        self.freeFunction = freeValue
        self.destroyFunction = destroy
    }

    deinit {
        destroyFunction(storage)
        storage.deallocate()
    }

    func isNull(column: Int, row: Int) -> Bool {
        guard column >= 0, column < columnCount, row >= 0, row < rowCount else { return true }
        return nullFunction(storage, UInt64(column), UInt64(row))
    }

    func string(column: Int, row: Int) -> String? {
        guard !isNull(column: column, row: row),
              let pointer = varcharFunction(storage, UInt64(column), UInt64(row)) else { return nil }
        defer { freeFunction(pointer) }
        return String(cString: pointer)
    }

    func hexDecodedString(column: Int, row: Int) -> String? {
        guard let hex = string(column: column, row: row) else { return nil }
        guard hex.utf8.count.isMultiple(of: 2) else { return nil }
        var data = Data(capacity: hex.utf8.count / 2)
        var highNibble: UInt8?
        for byte in hex.utf8 {
            let nibble: UInt8
            switch byte {
            case 48...57: nibble = byte - 48
            case 65...70: nibble = byte - 55
            case 97...102: nibble = byte - 87
            default: return nil
            }
            if let high = highNibble {
                data.append((high << 4) | nibble)
                highNibble = nil
            } else {
                highNibble = nibble
            }
        }
        return String(decoding: data, as: UTF8.self)
    }

    func int64(column: Int, row: Int) -> Int64? {
        guard !isNull(column: column, row: row) else { return nil }
        return int64Function(storage, UInt64(column), UInt64(row))
    }
}

import CoreData
import Foundation
import Harmony

final class ICloudDriveService: NSObject, Service
{
    static let shared = ICloudDriveService()

    let localizedName = NSLocalizedString("iCloud Drive", comment: "")
    let identifier = "com.brycecole.Harmony.iCloudDrive"

    private let containerIdentifier = "iCloud.br3dev.deltaicloud"
    private let queue = DispatchQueue(label: "com.brycecole.Delta.iCloudDriveSync")
    private let fileManager = FileManager.default

    private override init()
    {
        super.init()
    }
}

private extension ICloudDriveService
{
    enum ItemKind: String, Codable
    {
        case record
        case file
    }

    struct ItemMetadata: Codable
    {
        var kind: ItemKind
        var identifier: String
        var versionIdentifier: String
        var versionDate: Date
        var metadata: [String: String]
        var size: Int
    }

    struct ChangeToken: Codable
    {
        var versions: [String: String]
    }

    var rootDirectoryURL: URL? {
        guard let containerURL = self.fileManager.url(forUbiquityContainerIdentifier: self.containerIdentifier) else { return nil }
        return containerURL.appendingPathComponent("Documents", isDirectory: true).appendingPathComponent("Delta Sync", isDirectory: true)
    }

    func prepareRootDirectory() throws -> URL
    {
        guard let rootURL = self.rootDirectoryURL else { throw AuthenticationError.notAuthenticated }

        try self.fileManager.createDirectory(at: self.recordsDirectoryURL(rootURL: rootURL), withIntermediateDirectories: true)
        try self.fileManager.createDirectory(at: self.filesDirectoryURL(rootURL: rootURL), withIntermediateDirectories: true)
        return rootURL
    }

    func recordsDirectoryURL(rootURL: URL) -> URL
    {
        return rootURL.appendingPathComponent("Records", isDirectory: true)
    }

    func filesDirectoryURL(rootURL: URL) -> URL
    {
        return rootURL.appendingPathComponent("Files", isDirectory: true)
    }

    func encodedPathComponent(_ value: String) -> String
    {
        return Data(value.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
    }

    func recordDataURL(identifier: String, rootURL: URL) -> URL
    {
        let name = self.encodedPathComponent(identifier)
        return self.recordsDirectoryURL(rootURL: rootURL).appendingPathComponent(name).appendingPathExtension("json")
    }

    func recordMetadataURL(identifier: String, rootURL: URL) -> URL
    {
        let name = self.encodedPathComponent(identifier)
        return self.recordsDirectoryURL(rootURL: rootURL).appendingPathComponent(name).appendingPathExtension("metadata")
    }

    func fileDataURL(identifier: String, rootURL: URL) -> URL
    {
        let name = self.encodedPathComponent(identifier)
        return self.filesDirectoryURL(rootURL: rootURL).appendingPathComponent(name).appendingPathExtension("data")
    }

    func fileMetadataURL(identifier: String, rootURL: URL) -> URL
    {
        let name = self.encodedPathComponent(identifier)
        return self.filesDirectoryURL(rootURL: rootURL).appendingPathComponent(name).appendingPathExtension("metadata")
    }

    func stringMetadata(_ metadata: [HarmonyMetadataKey: Any]) -> [String: String]
    {
        return metadata.reduce(into: [:]) { result, entry in
            let key = entry.key.rawValue

            if let value = entry.value as? String
            {
                result[key] = value
            }
            else if let value = entry.value as? CustomStringConvertible
            {
                result[key] = value.description
            }
        }
    }

    func harmonyMetadata(_ metadata: [String: String]) -> [HarmonyMetadataKey: String]
    {
        return metadata.reduce(into: [:]) { result, entry in
            result[HarmonyMetadataKey(entry.key)] = entry.value
        }
    }

    func beginDownloadingIfNeeded(at url: URL) throws
    {
        let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        guard values?.isUbiquitousItem == true, values?.ubiquitousItemDownloadingStatus != .current else { return }

        try self.fileManager.startDownloadingUbiquitousItem(at: url)

        for _ in 0 ..< 300
        {
            let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
            if status == .current
            {
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    func readData(at url: URL) throws -> Data
    {
        try self.beginDownloadingIfNeeded(at: url)

        var coordinatorError: NSError?
        var result: Result<Data, Error>?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { coordinatedURL in
            result = Result { try Data(contentsOf: coordinatedURL) }
        }

        if let coordinatorError
        {
            throw coordinatorError
        }

        guard let result else { throw ServiceError.invalidResponse }
        return try result.get()
    }

    func write(_ data: Data, to url: URL) throws
    {
        try self.fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        var coordinatorError: NSError?
        var writeError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { coordinatedURL in
            do
            {
                try data.write(to: coordinatedURL, options: .atomic)
            }
            catch
            {
                writeError = error
            }
        }

        if let coordinatorError
        {
            throw coordinatorError
        }
        if let writeError
        {
            throw writeError
        }
    }

    func deleteItem(at url: URL) throws
    {
        guard self.fileManager.fileExists(atPath: url.path) else { return }

        var coordinatorError: NSError?
        var deletionError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(writingItemAt: url, options: .forDeleting, error: &coordinatorError) { coordinatedURL in
            do
            {
                try self.fileManager.removeItem(at: coordinatedURL)
            }
            catch
            {
                deletionError = error
            }
        }

        if let coordinatorError
        {
            throw coordinatorError
        }
        if let deletionError
        {
            throw deletionError
        }
    }

    func metadata(at url: URL) throws -> ItemMetadata
    {
        return try JSONDecoder().decode(ItemMetadata.self, from: self.readData(at: url))
    }

    func write(_ metadata: ItemMetadata, to url: URL) throws
    {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try self.write(encoder.encode(metadata), to: url)
    }

    func decodeMetadata(at url: URL) throws -> ItemMetadata
    {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ItemMetadata.self, from: self.readData(at: url))
    }

    func allRecordMetadata(rootURL: URL) throws -> [ItemMetadata]
    {
        let directoryURL = self.recordsDirectoryURL(rootURL: rootURL)
        let urls = try self.fileManager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])

        return try urls.filter { $0.pathExtension == "metadata" }.compactMap { url in
            let metadata = try self.decodeMetadata(at: url)
            return metadata.kind == .record ? metadata : nil
        }
    }

    func encodeChangeToken(_ metadata: [ItemMetadata]) throws -> Data
    {
        let versions = Dictionary(uniqueKeysWithValues: metadata.map { ($0.identifier, $0.versionIdentifier) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(ChangeToken(versions: versions))
    }

    func decodeChangeToken(_ data: Data) throws -> ChangeToken
    {
        do
        {
            return try JSONDecoder().decode(ChangeToken.self, from: data)
        }
        catch
        {
            throw FetchError.invalidChangeToken(data)
        }
    }

    func remoteRecord(from metadata: ItemMetadata, status: RecordStatus, context: NSManagedObjectContext) throws -> RemoteRecord
    {
        return try RemoteRecord(identifier: metadata.identifier,
                                versionIdentifier: metadata.versionIdentifier,
                                versionDate: metadata.versionDate,
                                metadata: self.harmonyMetadata(metadata.metadata),
                                status: status,
                                context: context)
    }

    func remoteFile(from metadata: ItemMetadata, context: NSManagedObjectContext) throws -> RemoteFile
    {
        return try RemoteFile(remoteIdentifier: metadata.identifier,
                              versionIdentifier: metadata.versionIdentifier,
                              size: metadata.size,
                              metadata: self.harmonyMetadata(metadata.metadata),
                              context: context)
    }

    func finish(_ progress: Progress)
    {
        progress.completedUnitCount = progress.totalUnitCount
    }

    func temporaryURL() -> URL
    {
        return self.fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
}

extension ICloudDriveService
{
    func authenticate(withPresentingViewController viewController: UIViewController, completionHandler: @escaping (Result<Account, AuthenticationError>) -> Void)
    {
        self.authenticateInBackground(completionHandler: completionHandler)
    }

    func authenticateInBackground(completionHandler: @escaping (Result<Account, AuthenticationError>) -> Void)
    {
        self.queue.async {
            do
            {
                _ = try self.prepareRootDirectory()
                completionHandler(.success(Account(name: NSLocalizedString("iCloud", comment: ""), emailAddress: nil)))
            }
            catch
            {
                completionHandler(.failure(AuthenticationError(error)))
            }
        }
    }

    func deauthenticate(completionHandler: @escaping (Result<Void, DeauthenticationError>) -> Void)
    {
        completionHandler(.success)
    }
}

extension ICloudDriveService
{
    func fetchAllRemoteRecords(context: NSManagedObjectContext, completionHandler: @escaping (Result<(Set<RemoteRecord>, Data), FetchError>) -> Void) -> Progress
    {
        let progress = Progress.discreteProgress(totalUnitCount: 1)

        self.queue.async {
            do
            {
                let rootURL = try self.prepareRootDirectory()
                let metadata = try self.allRecordMetadata(rootURL: rootURL)
                let token = try self.encodeChangeToken(metadata)

                context.perform {
                    do
                    {
                        let records = try Set(metadata.map { try self.remoteRecord(from: $0, status: .normal, context: context) })
                        self.finish(progress)
                        completionHandler(.success((records, token)))
                    }
                    catch
                    {
                        completionHandler(.failure(FetchError(error)))
                    }
                }
            }
            catch
            {
                completionHandler(.failure(FetchError(error)))
            }
        }

        return progress
    }

    func fetchChangedRemoteRecords(changeToken: Data, context: NSManagedObjectContext, completionHandler: @escaping (Result<(Set<RemoteRecord>, Set<String>, Data), FetchError>) -> Void) -> Progress
    {
        let progress = Progress.discreteProgress(totalUnitCount: 1)

        self.queue.async {
            do
            {
                let previousToken = try self.decodeChangeToken(changeToken)
                let rootURL = try self.prepareRootDirectory()
                let metadata = try self.allRecordMetadata(rootURL: rootURL)
                let currentVersions = Dictionary(uniqueKeysWithValues: metadata.map { ($0.identifier, $0.versionIdentifier) })
                let changedMetadata = metadata.filter { previousToken.versions[$0.identifier] != $0.versionIdentifier }
                let deletedIdentifiers = Set(previousToken.versions.keys).subtracting(currentVersions.keys)
                let nextToken = try self.encodeChangeToken(metadata)

                context.perform {
                    do
                    {
                        let records = try Set(changedMetadata.map { try self.remoteRecord(from: $0, status: .updated, context: context) })
                        self.finish(progress)
                        completionHandler(.success((records, deletedIdentifiers, nextToken)))
                    }
                    catch
                    {
                        completionHandler(.failure(FetchError(error)))
                    }
                }
            }
            catch
            {
                completionHandler(.failure(FetchError(error)))
            }
        }

        return progress
    }
}

extension ICloudDriveService
{
    func upload(_ record: AnyRecord, metadata: [HarmonyMetadataKey: Any], context: NSManagedObjectContext, completionHandler: @escaping (Result<RemoteRecord, RecordError>) -> Void) -> Progress
    {
        let progress = Progress.discreteProgress(totalUnitCount: 1)

        do
        {
            try record.perform { managedRecord in
                guard let localRecord = managedRecord.localRecord else { throw ValidationError.nilLocalRecord }

                let data = try JSONEncoder().encode(localRecord)
                let identifier = String(describing: record.recordID)
                let itemMetadata = ItemMetadata(kind: .record,
                                                identifier: identifier,
                                                versionIdentifier: UUID().uuidString,
                                                versionDate: localRecord.modificationDate,
                                                metadata: self.stringMetadata(metadata),
                                                size: data.count)

                self.queue.async {
                    do
                    {
                        let rootURL = try self.prepareRootDirectory()
                        try self.write(data, to: self.recordDataURL(identifier: identifier, rootURL: rootURL))
                        try self.write(itemMetadata, to: self.recordMetadataURL(identifier: identifier, rootURL: rootURL))

                        context.perform {
                            do
                            {
                                let remoteRecord = try self.remoteRecord(from: itemMetadata, status: .normal, context: context)
                                self.finish(progress)
                                completionHandler(.success(remoteRecord))
                            }
                            catch
                            {
                                completionHandler(.failure(RecordError(record, error)))
                            }
                        }
                    }
                    catch
                    {
                        completionHandler(.failure(RecordError(record, error)))
                    }
                }
            }
        }
        catch
        {
            completionHandler(.failure(RecordError(record, error)))
        }

        return progress
    }

    func download(_ record: AnyRecord, version: Version, context: NSManagedObjectContext, completionHandler: @escaping (Result<LocalRecord, RecordError>) -> Void) -> Progress
    {
        let progress = Progress.discreteProgress(totalUnitCount: 1)

        do
        {
            try record.perform { managedRecord in
                guard let remoteRecord = managedRecord.remoteRecord else { throw ValidationError.nilRemoteRecord }
                let identifier = remoteRecord.identifier

                self.queue.async {
                    do
                    {
                        let rootURL = try self.prepareRootDirectory()
                        let itemMetadata = try self.decodeMetadata(at: self.recordMetadataURL(identifier: identifier, rootURL: rootURL))
                        guard itemMetadata.versionIdentifier == version.identifier else { throw ServiceError.itemDoesNotExist }
                        let data = try self.readData(at: self.recordDataURL(identifier: identifier, rootURL: rootURL))

                        context.perform {
                            do
                            {
                                let decoder = JSONDecoder()
                                decoder.managedObjectContext = context
                                let localRecord = try decoder.decode(LocalRecord.self, from: data)
                                self.finish(progress)
                                completionHandler(.success(localRecord))
                            }
                            catch
                            {
                                completionHandler(.failure(RecordError(record, error)))
                            }
                        }
                    }
                    catch
                    {
                        completionHandler(.failure(RecordError(record, error)))
                    }
                }
            }
        }
        catch
        {
            completionHandler(.failure(RecordError(record, error)))
        }

        return progress
    }

    func delete(_ record: AnyRecord, completionHandler: @escaping (Result<Void, RecordError>) -> Void) -> Progress
    {
        let progress = Progress.discreteProgress(totalUnitCount: 1)

        do
        {
            try record.perform { managedRecord in
                guard let remoteRecord = managedRecord.remoteRecord else { throw ValidationError.nilRemoteRecord }
                let identifier = remoteRecord.identifier

                self.queue.async {
                    do
                    {
                        let rootURL = try self.prepareRootDirectory()
                        try self.deleteItem(at: self.recordMetadataURL(identifier: identifier, rootURL: rootURL))
                        try self.deleteItem(at: self.recordDataURL(identifier: identifier, rootURL: rootURL))
                        self.finish(progress)
                        completionHandler(.success)
                    }
                    catch
                    {
                        completionHandler(.failure(RecordError(record, error)))
                    }
                }
            }
        }
        catch
        {
            completionHandler(.failure(RecordError(record, error)))
        }

        return progress
    }

    func updateMetadata(_ metadata: [HarmonyMetadataKey: Any], for record: AnyRecord, completionHandler: @escaping (Result<Void, RecordError>) -> Void) -> Progress
    {
        let progress = Progress.discreteProgress(totalUnitCount: 1)

        do
        {
            try record.perform { managedRecord in
                guard let remoteRecord = managedRecord.remoteRecord else { throw ValidationError.nilRemoteRecord }
                let identifier = remoteRecord.identifier

                self.queue.async {
                    do
                    {
                        let rootURL = try self.prepareRootDirectory()
                        let metadataURL = self.recordMetadataURL(identifier: identifier, rootURL: rootURL)
                        var itemMetadata = try self.decodeMetadata(at: metadataURL)
                        itemMetadata.metadata = self.stringMetadata(metadata)
                        itemMetadata.versionIdentifier = UUID().uuidString
                        itemMetadata.versionDate = Date()
                        try self.write(itemMetadata, to: metadataURL)
                        self.finish(progress)
                        completionHandler(.success)
                    }
                    catch
                    {
                        completionHandler(.failure(RecordError(record, error)))
                    }
                }
            }
        }
        catch
        {
            completionHandler(.failure(RecordError(record, error)))
        }

        return progress
    }
}

extension ICloudDriveService
{
    func upload(_ file: File, for record: AnyRecord, metadata: [HarmonyMetadataKey: Any], context: NSManagedObjectContext, completionHandler: @escaping (Result<RemoteFile, FileError>) -> Void) -> Progress
    {
        let progress = Progress.discreteProgress(totalUnitCount: 1)
        progress.kind = .file

        self.queue.async {
            do
            {
                let data = try Data(contentsOf: file.fileURL)
                progress.totalUnitCount = Int64(max(data.count, 1))

                let identifier = String(describing: record.recordID) + ":" + file.identifier
                let itemMetadata = ItemMetadata(kind: .file,
                                                identifier: identifier,
                                                versionIdentifier: UUID().uuidString,
                                                versionDate: Date(),
                                                metadata: self.stringMetadata(metadata),
                                                size: data.count)
                let rootURL = try self.prepareRootDirectory()
                try self.write(data, to: self.fileDataURL(identifier: identifier, rootURL: rootURL))
                try self.write(itemMetadata, to: self.fileMetadataURL(identifier: identifier, rootURL: rootURL))

                context.perform {
                    do
                    {
                        let remoteFile = try self.remoteFile(from: itemMetadata, context: context)
                        self.finish(progress)
                        completionHandler(.success(remoteFile))
                    }
                    catch
                    {
                        completionHandler(.failure(FileError(file.identifier, error)))
                    }
                }
            }
            catch
            {
                completionHandler(.failure(FileError(file.identifier, error)))
            }
        }

        return progress
    }

    func download(_ remoteFile: RemoteFile, version: String?, completionHandler: @escaping (Result<File, FileError>) -> Void) -> Progress
    {
        let progress = Progress.discreteProgress(totalUnitCount: Int64(max(remoteFile.size, 1)))
        progress.kind = .file
        let identifier = remoteFile.remoteIdentifier

        self.queue.async {
            do
            {
                let rootURL = try self.prepareRootDirectory()
                let itemMetadata = try self.decodeMetadata(at: self.fileMetadataURL(identifier: identifier, rootURL: rootURL))
                if let version, itemMetadata.versionIdentifier != version
                {
                    throw ServiceError.itemDoesNotExist
                }

                let data = try self.readData(at: self.fileDataURL(identifier: identifier, rootURL: rootURL))
                let temporaryURL = self.temporaryURL()
                try data.write(to: temporaryURL, options: .atomic)
                self.finish(progress)
                completionHandler(.success(File(identifier: remoteFile.identifier, fileURL: temporaryURL)))
            }
            catch
            {
                completionHandler(.failure(FileError(remoteFile.identifier, error)))
            }
        }

        return progress
    }

    func delete(_ remoteFile: RemoteFile, completionHandler: @escaping (Result<Void, FileError>) -> Void) -> Progress
    {
        let progress = Progress.discreteProgress(totalUnitCount: 1)
        let identifier = remoteFile.remoteIdentifier

        self.queue.async {
            do
            {
                let rootURL = try self.prepareRootDirectory()
                try self.deleteItem(at: self.fileMetadataURL(identifier: identifier, rootURL: rootURL))
                try self.deleteItem(at: self.fileDataURL(identifier: identifier, rootURL: rootURL))
                self.finish(progress)
                completionHandler(.success)
            }
            catch
            {
                completionHandler(.failure(FileError(remoteFile.identifier, error)))
            }
        }

        return progress
    }
}

extension ICloudDriveService
{
    func fetchVersions(for record: AnyRecord, completionHandler: @escaping (Result<[Version], RecordError>) -> Void) -> Progress
    {
        let progress = Progress.discreteProgress(totalUnitCount: 1)

        do
        {
            try record.perform { managedRecord in
                guard let remoteRecord = managedRecord.remoteRecord else { throw ValidationError.nilRemoteRecord }
                let identifier = remoteRecord.identifier

                self.queue.async {
                    do
                    {
                        let rootURL = try self.prepareRootDirectory()
                        let metadata = try self.decodeMetadata(at: self.recordMetadataURL(identifier: identifier, rootURL: rootURL))
                        self.finish(progress)
                        completionHandler(.success([Version(identifier: metadata.versionIdentifier, date: metadata.versionDate)]))
                    }
                    catch
                    {
                        completionHandler(.failure(RecordError(record, error)))
                    }
                }
            }
        }
        catch
        {
            completionHandler(.failure(RecordError(record, error)))
        }

        return progress
    }

    func fetchVersions(for remoteFile: RemoteFile, completionHandler: @escaping (Result<[Version], FileError>) -> Void) -> Progress
    {
        let progress = Progress.discreteProgress(totalUnitCount: 1)
        let identifier = remoteFile.remoteIdentifier

        self.queue.async {
            do
            {
                let rootURL = try self.prepareRootDirectory()
                let metadata = try self.decodeMetadata(at: self.fileMetadataURL(identifier: identifier, rootURL: rootURL))
                self.finish(progress)
                completionHandler(.success([Version(identifier: metadata.versionIdentifier, date: metadata.versionDate)]))
            }
            catch
            {
                completionHandler(.failure(FileError(remoteFile.identifier, error)))
            }
        }

        return progress
    }
}

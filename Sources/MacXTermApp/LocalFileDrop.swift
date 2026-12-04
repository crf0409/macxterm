import AppKit
import MacXTermCore
import UniformTypeIdentifiers

enum PreparedUploadDrop: Sendable {
    case bookmarked(url: URL, bookmark: Data)
    case staged(url: URL, relativePath: String)
}

@MainActor enum LocalFileDrop {
    private static let promiseQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.macxterm.file-promises"
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    static var draggedTypes: [NSPasteboard.PasteboardType] {
        [.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    }

    static func canAccept(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
            || pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    static func fileURLs(from pasteboard: NSPasteboard) throws -> [URL] {
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [NSURL], !urls.isEmpty else {
            throw MacXError.message("未能读取拖入的本机文件地址，请用上传按钮重新选择。")
        }
        return urls.map { $0 as URL }
    }

    static func receiveDrop(
        from pasteboard: NSPasteboard,
        stageRoot: URL,
        onPrepared: @escaping @MainActor (PreparedUploadDrop) -> Void,
        onError: @escaping @MainActor (any Error) -> Void
    ) throws {
        let objects = pasteboard.readObjects(
            forClasses: [NSFilePromiseReceiver.self, NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) ?? []
        guard !objects.isEmpty else {
            throw MacXError.message("未能读取拖入的本机文件地址，请用上传按钮重新选择。")
        }
        for object in objects {
            if let receiver = object as? NSFilePromiseReceiver {
                let stageID = UUID().uuidString
                let stageDir = stageRoot.appendingPathComponent(stageID, isDirectory: true)
                try FileManager.default.createDirectory(
                    at: stageDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                receiver.receivePromisedFiles(atDestination: stageDir, options: [:], operationQueue: promiseQueue) {
                    fileURL, error in
                    if let error {
                        try? FileManager.default.removeItem(at: stageDir)
                        Task { @MainActor in onError(error) }
                        return
                    }
                    do {
                        try StagedUploadStore.normalizeStagedItem(at: fileURL)
                        let relativePath = "\(stageID)/\(fileURL.lastPathComponent)"
                        Task { @MainActor in onPrepared(.staged(url: fileURL, relativePath: relativePath)) }
                    } catch {
                        try? FileManager.default.removeItem(at: stageDir)
                        Task { @MainActor in onError(error) }
                    }
                }
            } else if let nsurl = object as? NSURL {
                let url = nsurl as URL
                let lease = SecurityScopedResource(url)
                if !StagedUploadStore.shouldStageDroppedURL(url),
                    FileManager.default.isReadableFile(atPath: url.path),
                    let bookmark = try? BookmarkStore.create(url, readOnly: true)
                {
                    withExtendedLifetime((nsurl, lease)) {
                        onPrepared(.bookmarked(url: url, bookmark: bookmark))
                    }
                } else {
                    Task.detached {
                        defer { withExtendedLifetime((nsurl, lease)) {} }
                        do {
                            let staged = try StagedUploadStore.stageCopy(of: url, in: stageRoot)
                            await onPrepared(.staged(url: staged.stagedURL, relativePath: staged.relativePath))
                        } catch {
                            await onError(error)
                        }
                    }
                }
            }
        }
    }

    static func fileURL(from provider: NSItemProvider) async throws -> URL {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                    if let data { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: error ?? MacXError.message("未能读取拖入的文件地址。")) }
                }
            }
            guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else {
                throw MacXError.message("拖入的项目没有有效的本机文件地址，请用上传按钮重新选择。")
            }
            return url
        }
        guard !provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
            provider.hasItemConformingToTypeIdentifier(UTType.item.identifier)
        else {
            throw MacXError.message("请拖入本机文件或文件夹。")
        }
        let stageRoot = try StagedUploadStore.defaultRoot()
        let suggestedName = provider.suggestedName
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
            _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { tempURL, error in
                guard let tempURL else {
                    continuation.resume(throwing: error ?? MacXError.message("未能接收拖入的文件副本。"))
                    return
                }
                do {
                    let staged = try StagedUploadStore.stageCopy(
                        of: tempURL, in: stageRoot, preferredName: suggestedName)
                    continuation.resume(returning: staged.stagedURL)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func fileURLs(from providers: [NSItemProvider]) async throws -> [URL] {
        var urls = [URL]()
        for provider in providers {
            urls.append(try await fileURL(from: provider))
        }
        return urls
    }
}

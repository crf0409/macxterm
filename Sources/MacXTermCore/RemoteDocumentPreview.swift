import Foundation
import UniformTypeIdentifiers

public enum RemoteFileOpenAction: Sendable, Equatable {
    case directory, textEditor, documentPreview

    private static let textExtensions: Set<String> = [
        "txt", "text", "md", "markdown", "rst", "json", "jsonl", "ndjson", "yaml", "yml", "toml",
        "ini", "cfg", "conf", "config", "properties", "env", "xml", "plist", "svg", "csv", "tsv",
        "log", "out", "err", "sql", "graphql", "html", "htm", "xhtml", "css", "scss", "sass", "less",
        "js", "mjs", "cjs", "ts", "tsx", "jsx", "vue", "svelte", "py", "pyi", "sh", "bash", "zsh",
        "fish", "ksh", "csh", "command", "tool", "bat", "ps1", "c", "h", "cpp", "cxx", "cc", "hpp",
        "hxx", "m", "mm", "swift", "rs", "go", "java", "kt", "kts", "scala", "groovy", "rb", "php",
        "pl", "pm", "lua", "r", "jl", "dart", "ex", "exs", "erl", "hs", "clj", "lisp", "scm", "vim",
        "el", "tex", "bib", "sty", "cls", "cmake", "mk", "mak", "gradle", "dockerfile", "gitignore",
        "gitattributes", "editorconfig", "slurm", "pbs", "sbatch", "in", "inp", "mdp", "gro", "top",
        "itp", "xyz", "pdb", "mol2", "cif",
    ]

    private static let previewExtensions: Set<String> = [
        // Documents, spreadsheets, presentations, eBooks
        "pdf", "doc", "docx", "docm", "dot", "dotx", "dotm", "xls", "xlsx", "xlsm", "xlsb", "xlt",
        "xltx", "ppt", "pptx", "pptm", "pps", "ppsx", "pot", "potx", "pages", "numbers", "key",
        "rtf", "rtfd", "odt", "ods", "odp", "epub", "mobi", "djvu", "ps", "eps",
        // Images
        "png", "jpg", "jpeg", "jpe", "gif", "webp", "bmp", "dib", "tif", "tiff", "heic", "heif",
        "avif", "ico", "icns", "psd", "ai", "raw", "cr2", "nef", "arw", "dng", "exr", "hdr", "tga",
        // Audio & Video
        "mp4", "m4v", "mov", "avi", "mkv", "webm", "wmv", "flv", "mpg", "mpeg", "mp3", "wav", "m4a",
        "aac", "flac", "ogg", "opus", "wma", "aiff", "mid", "midi",
        // 3D & CAD
        "usdz", "usd", "usda", "usdc", "stl", "obj", "dae", "ply", "fbx", "gltf", "glb", "3ds",
        "step", "stp", "iges", "igs", "dwg", "dxf",
        // Archives, packages, scientific & binary formats
        "zip", "tar", "gz", "tgz", "bz2", "tbz2", "xz", "txz", "zst", "7z", "rar", "dmg", "pkg",
        "iso", "whl", "jar", "war", "apk", "ipa", "deb", "rpm", "sqlite", "sqlite3", "db", "mdb",
        "npy", "npz", "pkl", "pickle", "pt", "pth", "ckpt", "safetensors", "onnx", "pb", "tflite",
        "h5", "hdf5", "nc", "cdf", "parquet", "feather", "arrow", "orc", "avro", "wasm", "o", "a",
        "so", "dylib", "dll", "exe", "bin", "dat", "trr", "xtc", "dcd", "edr", "tpr", "cpt", "pyc",
        "pyo", "class", "woff", "woff2", "ttf", "otf",
    ]

    public static func action(for entry: RemoteEntry) -> Self {
        if entry.attributes.isDirectory { return .directory }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        if ext.isEmpty || textExtensions.contains(ext) { return .textEditor }
        if previewExtensions.contains(ext) { return .documentPreview }
        if let utType = UTType(filenameExtension: ext), utType.isDeclared {
            if (utType.conforms(to: .text) || utType.conforms(to: .sourceCode) || utType.conforms(to: .script))
                && !utType.conforms(to: .rtf) && !utType.conforms(to: .rtfd)
            {
                return .textEditor
            }
            return .documentPreview
        }
        return .textEditor
    }
}

public struct RemotePreviewDocument: Sendable {
    public let remotePath: String
    public let localURL: URL
    public var name: String { localURL.lastPathComponent }
    fileprivate init(remotePath: String, localURL: URL) {
        self.remotePath = remotePath; self.localURL = localURL
    }
    public func discard() { try? FileManager.default.removeItem(at: localURL.deletingLastPathComponent()) }
}

public enum RemoteDocumentPreview {
    public static let maximumBytes: UInt64 = 100 * 1024 * 1024
    public static func validate(_ entry: RemoteEntry) throws {
        guard entry.attributes.isRegular, !entry.attributes.isSymbolicLink else {
            throw MacXError.message("只能预览普通文件，请先下载符号链接或特殊文件。")
        }
        guard entry.attributes.size <= maximumBytes else {
            throw MacXError.message("在线预览支持不超过 100 MB 的文件，请使用下载功能。")
        }
        _ = try RemotePath.join("/", entry.name)
    }
    public static func stage(_ entry: RemoteEntry, using service: SFTPService, root: URL) async throws -> RemotePreviewDocument {
        try validate(entry)
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let destination = directory.appendingPathComponent(entry.name)
        do {
            try await service.download(entry.path, to: destination, maximumBytes: maximumBytes)
            try Task.checkCancellation()
            let size = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size >= 0, UInt64(size) <= maximumBytes else {
                throw MacXError.message("文件已变大，超出 100 MB 预览范围，请使用下载功能。")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            return RemotePreviewDocument(remotePath: entry.path, localURL: destination)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}

import AppKit
import MacXTermCore
import QuickLookUI

@MainActor final class RemotePreviewController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var preview: QLPreviewView?
    private var document: RemotePreviewDocument?
    private var onDownload: (() -> Void)?

    func show(_ document: RemotePreviewDocument, onDownload: (() -> Void)? = nil) throws {
        close()
        let frame = NSRect(x: 0, y: 0, width: 960, height: 740)
        let window = NSWindow(
            contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered,
            defer: false)
        window.title = document.name + " · 在线预览（只读）"
        window.identifier = NSUserInterfaceItemIdentifier("remote-document-preview")
        window.minSize = NSSize(width: 640, height: 480)
        window.isReleasedWhenClosed = false
        window.delegate = self
        guard let preview = QLPreviewView(frame: frame, style: .normal) else {
            document.discard(); window.close()
            throw MacXError.message("无法启动系统文档预览，请使用下载功能。")
        }
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.autostarts = true
        preview.shouldCloseWithWindow = false
        preview.previewItem = document.localURL as NSURL

        let container = NSView(frame: frame)
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false

        let hint = NSTextField(labelWithString: "只读预览副本 · 关闭此窗口后自动清理")
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.translatesAutoresizingMaskIntoConstraints = false

        let openButton = NSButton(title: "用本机应用打开", target: self, action: #selector(openInLocalApp))
        openButton.bezelStyle = .rounded
        openButton.controlSize = .small
        openButton.translatesAutoresizingMaskIntoConstraints = false

        let downloadButton = NSButton(title: "下载到本地…", target: self, action: #selector(downloadFile))
        downloadButton.bezelStyle = .rounded
        downloadButton.controlSize = .small
        downloadButton.isHidden = onDownload == nil
        downloadButton.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(hint)
        bar.addSubview(openButton)
        bar.addSubview(downloadButton)
        container.addSubview(bar)
        container.addSubview(divider)
        container.addSubview(preview)

        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: container.topAnchor),
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 38),
            hint.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
            hint.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            downloadButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -14),
            downloadButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            openButton.trailingAnchor.constraint(
                equalTo: onDownload == nil ? bar.trailingAnchor : downloadButton.leadingAnchor,
                constant: onDownload == nil ? -14 : -8),
            openButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            hint.trailingAnchor.constraint(lessThanOrEqualTo: openButton.leadingAnchor, constant: -12),
            divider.topAnchor.constraint(equalTo: bar.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            preview.topAnchor.constraint(equalTo: divider.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        window.contentView = container
        self.document = document
        self.preview = preview
        self.onDownload = onDownload
        self.window = window
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func openInLocalApp() {
        guard let url = document?.localURL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func downloadFile() {
        onDownload?()
    }

    func close() {
        if let window { window.close() }
        else { document?.discard(); document = nil; preview = nil; onDownload = nil }
    }
    func windowWillClose(_ notification: Notification) {
        preview?.close(); preview = nil
        document?.discard(); document = nil; onDownload = nil; window = nil
    }
}

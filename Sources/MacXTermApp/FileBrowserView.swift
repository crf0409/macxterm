import AppKit
import MacXTermCore
import SwiftUI

struct FileBrowserView: View {
    @Environment(AppModel.self) private var model
    @Bindable var tab: TerminalSession
    @State private var pathInput = ""
    @State private var dropTarget = false
    var body: some View {
        NativeFileDropTarget(content: browserContent, enabled: tab.fileService != nil,
            isTargeted: $dropTarget, onDrop: acceptUploadDrop,
            onError: { model.errorMessage = "无法读取拖入的文件地址：\($0.localizedDescription)" })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { pathInput = tab.directory }
            .onChange(of: tab.directory) { _, path in pathInput = path }
    }
    private var browserContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    model.loadDirectory(tab, path: RemotePath.parent(tab.directory))
                } label: {
                    Image(systemName: "arrow.up")
                }.help("上级目录")
                TextField("远程路径", text: $pathInput).textFieldStyle(.plain).font(.system(size: 12, design: .monospaced))
                    .onSubmit { model.loadDirectory(tab, path: pathInput) }
                Button {
                    model.loadDirectory(tab)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }.help("刷新")
            }.buttonStyle(.borderless).padding(10).background(.quaternary.opacity(0.45))
            HStack(spacing: 14) {
                Button {
                    model.chooseUpload(tab: tab)
                } label: {
                    Label("上传", systemImage: "arrow.up.doc")
                }
                Button {
                    if let entry = tab.selectedEntry { model.download(entry, host: tab.host) }
                } label: {
                    Label("下载", systemImage: "arrow.down.doc")
                }.disabled(tab.selectedEntry == nil)
                Spacer()
                Toggle(isOn: Binding(
                    get: { model.configuration.showHiddenFiles },
                    set: { visible in
                        model.configuration.showHiddenFiles = visible
                        model.saveConfiguration()
                        if !visible, let entry = tab.selectedEntry, entry.name.hasPrefix(".") {
                            tab.selectedFile = nil
                        }
                    }
                )) {
                    Label("隐藏文件", systemImage: model.configuration.showHiddenFiles ? "eye" : "eye.slash")
                }.toggleStyle(.button).help("显示或隐藏以 . 开头的文件")
            }.font(.caption).buttonStyle(.borderless).padding(10)
            if tab.loadingFiles { ProgressView().controlSize(.small).padding(10) }
            if !tab.fileError.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Label("无法浏览文件", systemImage: "exclamationmark.triangle")
                    Text(tab.fileError).font(.caption).textSelection(.enabled)
                    Button("重试") { model.loadDirectory(tab) }
                }.padding(12).foregroundStyle(.secondary)
            }
            HStack {
                sortButton("名称", field: .name)
                Spacer()
                sortButton("修改时间", field: .modified)
            }.font(.system(size: 11)).padding(.horizontal, 14).padding(.vertical, 5)
                .background(.quaternary.opacity(0.3))
            List(selection: $tab.selectedFile) {
                ForEach(displayedEntries) { entry in
                    HStack(spacing: 9) {
                        Image(
                            systemName: entry.attributes.isSymbolicLink
                                ? "link" : entry.attributes.isDirectory ? "folder.fill" : "doc.text"
                        ).foregroundStyle(entry.attributes.isDirectory ? Color.accentColor : Color.secondary).frame(
                            width: 18)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.name).lineLimit(1).truncationMode(.middle)
                            HStack(spacing: 5) {
                                if !entry.attributes.isDirectory {
                                    Text(
                                        ByteCountFormatter.string(
                                            fromByteCount: Int64(clamping: entry.attributes.size), countStyle: .file))
                                }
                                Text(
                                    Date(timeIntervalSince1970: Double(entry.attributes.modified)),
                                    format: .dateTime.month().day().hour().minute())
                            }.font(.system(size: 10)).foregroundStyle(.tertiary)
                        }
                        Spacer(minLength: 0)
                        if model.isOpeningFile(entry, host: tab.host) {
                            ProgressView().controlSize(.mini).help("正在打开文件…")
                        }
                    }.padding(.vertical, 3).tag(entry.path).contentShape(Rectangle())
                        .onDrag {
                            let item = RemoteFileDrag(hostID: tab.host.id, path: entry.path, isDirectory: entry.attributes.isDirectory)
                            let provider = NSItemProvider()
                            provider.registerDataRepresentation(forTypeIdentifier: RemoteFileDrag.type, visibility: .ownProcess) { completion in
                                completion(try? JSONEncoder().encode(item), nil); return nil
                            }
                            return provider
                        }
                        .onTapGesture(count: 2) { model.activateFile(entry, tab: tab) }
                        .contextMenu {
                            if entry.attributes.isDirectory {
                                Button("打开目录") { model.loadDirectory(tab, path: entry.path) }
                            } else {
                                Button("在线预览") { model.previewFile(entry, host: tab.host) }.disabled(entry.attributes.isSymbolicLink)
                                if RemoteFileOpenAction.action(for: entry) == .textEditor {
                                    Button("用关联编辑器打开") { model.editFile(entry, host: tab.host) }
                                }
                            }
                            Button("下载") { model.download(entry, host: tab.host) }.disabled(
                                entry.attributes.isSymbolicLink)
                            Button("复制路径") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(entry.path, forType: .string)
                            }
                        }
                }
            }.listStyle(.sidebar)
            Text(dropTarget ? "松开以上传到当前目录" : "拖入文件上传 · 双击预览文档或编辑文本").font(.system(size: 10)).foregroundStyle(
                dropTarget ? Color.accentColor : Color.secondary
            ).padding(10).frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .overlay {
            if dropTarget {
                RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 2).padding(4).allowsHitTesting(
                    false)
            }
        }
    }
    private var displayedEntries: [RemoteEntry] {
        RemoteEntry.sorted(
            RemoteEntry.visibleEntries(tab.entries, showHidden: model.configuration.showHiddenFiles),
            by: model.configuration.fileSortField, ascending: model.configuration.fileSortAscending)
    }
    /// Clicking the active column flips the order; another column starts with A→Z or newest first.
    private func sortButton(_ title: LocalizedStringKey, field: RemoteSortField) -> some View {
        let active = model.configuration.fileSortField == field
        let ascending = model.configuration.fileSortAscending
        let current = field == .name ? (ascending ? "A → Z" : "Z → A") : (ascending ? "最早在前" : "最新在前")
        return Button {
            if active {
                model.configuration.fileSortAscending.toggle()
            } else {
                model.configuration.fileSortField = field
                model.configuration.fileSortAscending = field == .name
            }
            model.saveConfiguration()
        } label: {
            HStack(spacing: 3) {
                Text(title)
                if active {
                    Image(systemName: ascending ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold))
                }
            }.fontWeight(active ? .semibold : .regular)
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .help(active ? "当前：\(current)，点击切换升序或降序" : "按此列排序")
            .accessibilityLabel(Text(title))
            .accessibilityValue(active ? current : "")
    }
    private func acceptUploadDrop(_ item: PreparedUploadDrop) {
        guard tab.fileService != nil else {
            if case .staged(_, let relativePath) = item, let root = try? StagedUploadStore.defaultRoot() {
                StagedUploadStore.removeStage(relativePath: relativePath, in: root)
            }
            return
        }
        let directory = tab.directory
        model.uploadDropped(item, tab: tab, directory: directory)
    }
}

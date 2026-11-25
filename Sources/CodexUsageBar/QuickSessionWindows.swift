import AppKit
import SwiftUI

private func shortPath(_ path: String) -> String {
    (path as NSString).abbreviatingWithTildeInPath
}

private func folderName(_ path: String) -> String {
    URL(fileURLWithPath: path).lastPathComponent
}

private final class QuickDirectories: ObservableObject {
    private let defaults: UserDefaults
    @Published private(set) var paths: [String]
    @Published var lastUsed: String? {
        didSet { defaults.set(lastUsed, forKey: "lastQuickDirectory") }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        paths = defaults.stringArray(forKey: "quickDirectories") ?? []
        lastUsed = defaults.string(forKey: "lastQuickDirectory")
    }

    func add(from window: NSWindow?, completion: @escaping (String) -> Void) {
        guard let window else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.allowsMultipleSelection = true
        picker.prompt = "添加"
        picker.beginSheetModal(for: window) { response in
            guard response == .OK else { return }
            let selected = picker.urls.map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
            for path in selected where !self.paths.contains(path) { self.paths.append(path) }
            self.defaults.set(self.paths, forKey: "quickDirectories")
            if let first = selected.first { completion(first) }
        }
    }

    func remove(_ path: String) {
        paths.removeAll { $0 == path }
        if lastUsed == path { lastUsed = nil }
        defaults.set(paths, forKey: "quickDirectories")
    }
}

private struct DirectoryRow: View {
    let path: String
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder")
            VStack(alignment: .leading, spacing: 2) {
                Text(folderName(path)).fontWeight(.medium)
                Text(shortPath(path)).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
        }.padding(.vertical, 3).help(path)
    }
}

private struct DirectoryManager: View {
    @ObservedObject var directories: QuickDirectories
    let hotKey: GlobalHotKey
    let add: (@escaping (String) -> Void) -> Void
    @State private var selected: String?
    @State private var shortcut = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("快速新建会话快捷键")
                Spacer()
                Button(shortcut) {
                    hotKey.configure(title: "快速新建会话快捷键", action: "快速新建会话")
                    shortcut = hotKey.shortcutLabel
                }
            }
            List(directories.paths, id: \.self, selection: $selected) { path in
                DirectoryRow(path: path).tag(path)
            }.overlay {
                if directories.paths.isEmpty { Text("还没有快速工作目录").foregroundStyle(.secondary) }
            }
            HStack {
                Button("添加目录…") { add { selected = $0 } }
                Button("移除所选目录") {
                    if let selected { directories.remove(selected) }
                    selected = nil
                }.disabled(selected == nil)
            }
        }.padding(16).frame(minWidth: 440, minHeight: 280)
            .onAppear { shortcut = hotKey.shortcutLabel }
    }
}

private final class QuickComposer: ObservableObject {
    @Published var query = ""
    @Published var selected: String?
    @Published var composing = false
    @Published var prompt = ""
    @Published var error: String?
    let directories: QuickDirectories
    let enqueue: (String, String) throws -> Void
    let close: () -> Void

    init(_ directories: QuickDirectories, enqueue: @escaping (String, String) throws -> Void, close: @escaping () -> Void) {
        self.directories = directories
        self.enqueue = enqueue
        self.close = close
        selected = directories.lastUsed ?? directories.paths.first
    }

    var matches: [String] {
        directories.paths.filter { query.isEmpty || shortPath($0).localizedCaseInsensitiveContains(query)
            || $0.localizedCaseInsensitiveContains(query) }
    }

    func move(_ offset: Int) {
        let paths = matches
        guard !paths.isEmpty else { return }
        let index = selected.flatMap { paths.firstIndex(of: $0) } ?? 0
        selected = paths[max(0, min(paths.count - 1, index + offset))]
    }

    func choose() {
        guard let selected, matches.contains(selected) else { return }
        composing = true
    }

    func submit() {
        guard let selected, composing, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            try enqueue(selected, prompt)
            directories.lastUsed = selected
            close()
        } catch { self.error = error.localizedDescription }
    }
}

private final class QuickPanel: NSPanel {
    weak var composer: QuickComposer?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, attachedSheet == nil, let composer,
           (firstResponder as? NSTextInputClient)?.hasMarkedText() != true {
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            switch (event.keyCode, flags) {
            case (53, []): composer.close(); return
            case (125, []) where !composer.composing: composer.move(1); return
            case (126, []) where !composer.composing: composer.move(-1); return
            case (36, []), (76, []):
                if !composer.composing, !composer.matches.isEmpty { composer.choose(); return }
            case (36, .command), (76, .command):
                if composer.composing { composer.submit(); return }
            default: break
            }
        }
        super.sendEvent(event)
    }
}

private struct QuickComposerView: View {
    @ObservedObject var composer: QuickComposer
    @ObservedObject var directories: QuickDirectories
    let add: (@escaping (String) -> Void) -> Void
    @FocusState private var focused: Field?
    private enum Field { case search, prompt }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if composer.composing, let selected = composer.selected {
                HStack {
                    Button { composer.composing = false } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("返回目录列表")
                    DirectoryRow(path: selected)
                }
                TextEditor(text: $composer.prompt).font(.body).focused($focused, equals: .prompt)
                    .border(Color.secondary.opacity(0.3)).accessibilityLabel("首条消息")
                if let error = composer.error { Text(error).foregroundStyle(.red) }
                HStack {
                    Text("↩ 换行").foregroundStyle(.secondary)
                    Spacer()
                    Button("创建会话  ⌘↩") { composer.submit() }
                        .buttonStyle(.borderedProminent)
                        .disabled(composer.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                TextField("搜索工作目录名称或路径", text: $composer.query)
                    .focused($focused, equals: .search)
                    .onChange(of: composer.query) { _ in
                        if !composer.matches.contains(composer.selected ?? "") { composer.selected = composer.matches.first }
                    }
                if directories.paths.isEmpty {
                    Spacer()
                    Button("添加工作目录…") { add { composer.selected = $0; focused = .search } }
                        .frame(maxWidth: .infinity)
                    Spacer()
                } else if composer.matches.isEmpty {
                    Text("没有匹配的目录").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollViewReader { reader in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(composer.matches, id: \.self) { path in
                                    Button {
                                        composer.selected = path
                                        composer.choose()
                                    } label: {
                                        DirectoryRow(path: path).padding(.horizontal, 8)
                                            .background(RoundedRectangle(cornerRadius: 5)
                                                .fill(composer.selected == path ? Color.accentColor.opacity(0.22) : .clear))
                                            .contentShape(Rectangle())
                                    }.buttonStyle(.plain).id(path)
                                }
                            }
                        }.onChange(of: composer.selected) { reader.scrollTo($0) }
                            .onAppear { if let path = composer.selected { reader.scrollTo(path) } }
                    }
                }
                Text("↑ ↓ 选择目录     ↩ 继续     Esc 关闭").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(16)
            .onAppear { focused = .search }
            .onChange(of: composer.composing) { focused = $0 ? .prompt : .search }
    }
}

final class QuickSessionWindows {
    let hotKey: GlobalHotKey
    private let directories: QuickDirectories
    private var manager: NSWindow?
    private var panel: QuickPanel?
    private let enqueue: (String, String) throws -> Void

    init(defaults: UserDefaults = .standard, enqueue: @escaping (String, String) throws -> Void) {
        self.enqueue = enqueue
        directories = QuickDirectories(defaults: defaults)
        hotKey = GlobalHotKey(defaultsKey: "quickSessionHotKey", defaults: defaults)
    }

    func manage() {
        if manager == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 340),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "快速工作目录"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: DirectoryManager(directories: directories, hotKey: hotKey) {
                [weak window, directories] done in directories.add(from: window, completion: done)
            })
            window.center()
            manager = window
        }
        NSApp.activate(ignoringOtherApps: true)
        manager?.makeKeyAndOrderFront(nil)
    }

    func show() {
        if let panel, panel.isVisible { panel.makeKeyAndOrderFront(nil); return }
        let panel = QuickPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 290),
                               styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        self.panel = panel
        panel.title = "快速新建会话"
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        let composer = QuickComposer(directories, enqueue: enqueue) { [weak panel] in panel?.close() }
        panel.composer = composer
        panel.contentView = NSHostingView(rootView: QuickComposerView(composer: composer, directories: directories) {
            [weak panel, directories] done in directories.add(from: panel, completion: done)
        })
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }
}

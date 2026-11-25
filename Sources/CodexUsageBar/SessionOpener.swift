import AppKit

enum SessionOpener {
    static let desktopBundleID = "com.openai.codex"

    static func applicationURL(workspace: NSWorkspace = .shared) -> URL? {
        let installed = URL(fileURLWithPath: "/Applications/ChatGPT.app", isDirectory: true)
        let candidates = [installed, workspace.urlForApplication(withBundleIdentifier: desktopBundleID)]
            .compactMap { $0 }
        return candidates.first { url in
            !url.pathComponents.contains(".Trash") && Bundle(url: url)?.bundleIdentifier == desktopBundleID
        }
    }

    static func open(_ entry: SessionEntry, completion: @escaping (Result<Void, Error>) -> Void) {
        guard !entry.identity.isChatGPTHistory else {
            completion(.failure(OpenError.chatNavigationUnavailable))
            return
        }
        guard let url = entry.desktopURL, let application = applicationURL() else {
            completion(.failure(OpenError.desktopNotFound))
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: application, configuration: configuration) { app, error in
            DispatchQueue.main.async {
                if let error {
                    completion(.failure(error))
                } else if app?.bundleIdentifier == desktopBundleID {
                    completion(.success(()))
                } else {
                    completion(.failure(OpenError.unexpectedApplication))
                }
            }
        }
    }

    private enum OpenError: LocalizedError {
        case desktopNotFound
        case unexpectedApplication
        case chatNavigationUnavailable

        var errorDescription: String? {
            switch self {
            case .desktopNotFound: return "未找到新版 ChatGPT 桌面应用，请确认已安装。"
            case .unexpectedApplication: return "系统返回的应用与新版 ChatGPT 不一致。"
            case .chatNavigationUnavailable:
                return "这条记录来自 ChatGPT 会话目录。当前无法从外部菜单直接定位原会话，请在 ChatGPT 的最近列表或搜索中打开。"
            }
        }
    }
}

import SwiftUI

/// Hermes Web 面板。
///
/// 每次点「打开」都会重新定位 hermes 可执行文件并执行 `hermes webapp`，
/// 所以拿到的永远是当前的界面版本。只支持新版 hermes：旧版没有这个
/// 子命令，会明确告诉用户。
struct HermesWebView: View {

    @State private var status: String?
    @State private var isWorking = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.t("Hermes Web 面板"))
                        .font(.title3.weight(.semibold))
                    Text(L10n.t("每次点击都会自动定位 hermes 可执行文件，执行 hermes webapp 打开面板。旧的 hermes 没有这个子命令，会明确提示。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    Button {
                        open()
                    } label: {
                        if isWorking {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(L10n.t("打开 Hermes Web Dashboard"))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isWorking)

                    Button {
                        createShortcut()
                    } label: {
                        Text(L10n.t("创建 Hermes Web 快捷方式"))
                    }
                    .buttonStyle(.bordered)
                }

                if let status {
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 560, minHeight: 360)
    }

    private func open() {
        isWorking = true
        status = nil
        Task {
            defer { isWorking = false }
            do {
                let binary = try await HermesWebApp.openDashboard()
                status = L10n.f("已执行 {0}，面板会在浏览器里打开。", binary.lastPathComponent)
            } catch {
                status = describe(error)
            }
        }
    }

    private func createShortcut() {
        do {
            let url = try HermesWebApp.createShortcut()
            status = L10n.f("已创建 {0}", url.path)
        } catch {
            status = describe(error)
        }
    }

    /// 把错误翻成人话。
    private func describe(_ error: Error) -> String {
        if let webError = error as? HermesWebAppError {
            switch webError {
            case .notFound:
                return L10n.t("找不到 hermes 可执行文件。")
            case .unsupportedVersion:
                return L10n.t("这个 hermes 没有 webapp 子命令，请升级到新版。")
            case .launchFailed(let detail):
                return L10n.f("启动失败：{0}", detail)
            }
        }
        return error.localizedDescription
    }
}

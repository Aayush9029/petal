import Onboarding
import SwiftUI

struct AboutView: View {
    private let appInfo: AboutAppInfo
    var updatesModel: CheckForUpdatesModel?

    init(updatesModel: CheckForUpdatesModel? = nil) {
        appInfo = AboutAppInfo()
        self.updatesModel = updatesModel
    }

    var body: some View {
        VStack {
            Spacer()

            logoSection

            infoSection

            updateButton

            copyright

            Spacer()
        }
        .frame(width: 280, height: 500 - 28)
        .background {
            Color.clear
                .background(.ultraThinMaterial)
                .ignoresSafeArea()
        }
    }

    private var logoSection: some View {
        VStack(spacing: 2) {
            PetalBurstMark(
                side: 87,
                page: CGRect(x: -140, y: -152, width: 280, height: 500),
                textArea: CGRect(x: -104, y: 50, width: 208, height: 280)
            )
            .padding(.vertical, 28)

            Text("Petal")
                .font(.title.bold())

            Text("Version \(appInfo.version), \(appInfo.buildYear)")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.bottom)
    }

    private var infoSection: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            row("Build") { Text(appInfo.build).textSelection(.enabled) }
            row("Last Checked") { Text(lastCheck) }
            row("Source") { Link("GitHub", destination: URL(string: "https://github.com/Aayush9029/petal")!) }
            row("Designed By") { Link("Aayush", destination: URL(string: "https://aayush.art")!) }
            row("Made In") { Text("Toronto, CA") }
        }
        .font(.subheadline)
    }

    private func row(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            value()
        }
    }

    private var lastCheck: String {
        guard let date = updatesModel?.lastCheckDate else { return "Never" }
        return date.formatted(.relative(presentation: .named))
    }

    private var updateButton: some View {
        Button("Check for Updates…") {
            updatesModel?.checkForUpdates()
        }
        .settingsGlassButtonStyle()
        .disabled(!(updatesModel?.canCheckForUpdates ?? false))
        .padding()
    }

    private var copyright: some View {
        Text("Copyright \u{00A9} Aayush Pokharel, \(appInfo.buildYear)")
            .font(.caption2)
            .foregroundStyle(.tertiary)
    }
}

private struct AboutAppInfo {
    let version: String
    let build: String
    let buildYear: String

    init() {
        let bundle = Bundle.main
        version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
        build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "Unknown"
        buildYear = Calendar.current.component(.year, from: Date()).description
    }
}

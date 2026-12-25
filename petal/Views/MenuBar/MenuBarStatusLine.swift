import AppFeature
import SwiftUI

struct MenuBarStatusLine: View {
    let viewModel: MenuBarContentViewModel

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(tint)
                .frame(width: 8, height: 8)
                .frame(width: 16)
            Text(viewModel.statusHeadline)
                .lineLimit(1)
                .monospacedDigit()
            Spacer(minLength: 0)
        }
        .font(.system(size: 13, weight: .semibold))
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .accessibilityElement(children: .combine)
        .help(viewModel.statusHeadline)
    }

    private var tint: Color {
        if let download = viewModel.downloadStatus {
            return download.isPaused ? .yellow : .blue
        }
        if viewModel.iconState == .idle, viewModel.shouldShowPermissionsSection { return .yellow }
        return switch viewModel.iconState {
        case .recording: .red
        case .working: .orange
        case .error: .red
        case .idle: .green
        }
    }
}

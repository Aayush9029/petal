import Shared
import SwiftUI

struct SpeechModelRoutes: View {
    let models: [ModelOption]
    @Binding var dictationModel: ModelOption?
    @Binding var fileModel: ModelOption?

    var body: some View {
        VStack(spacing: 0) {
            row(
                title: "Dictation",
                description: "Runs each time you record, so a fast model works best.",
                systemImage: "mic.fill"
            ) {
                Picker("Dictation", selection: $dictationModel) {
                    ForEach(models) { model in
                        Text(model.displayName).tag(ModelOption?.some(model))
                    }
                }
            }

            SettingsCardDivider()

            row(
                title: "Audio Files",
                description: "Dropped and chosen files can use a slower, more accurate model.",
                systemImage: "waveform"
            ) {
                Picker("Audio Files", selection: $fileModel) {
                    Text("Same as Dictation").tag(ModelOption?.none)
                    ForEach(models.filter { $0 != dictationModel }) { model in
                        Text(model.displayName).tag(ModelOption?.some(model))
                    }
                }
            }
        }
    }

    private func row(
        title: String,
        description: String,
        systemImage: String,
        @ViewBuilder picker: () -> some View
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.semibold))
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            picker()
                .labelsHidden()
                .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

#Preview {
    SpeechModelRoutes(
        models: [.parakeetTDTCTC110M, .nemotronUnified06B, .qwen3ASR17B8bit],
        dictationModel: .constant(.parakeetTDTCTC110M),
        fileModel: .constant(.qwen3ASR17B8bit)
    )
    .frame(width: 480)
}

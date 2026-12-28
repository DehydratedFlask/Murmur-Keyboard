import SwiftUI

/// The same readiness presentation is used on capture and model settings.
struct ModelStatusView: View {
    @ObservedObject var service: TranscriptionService

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: service.modelState == .loaded ? "checkmark.circle" : "cpu")
                    .font(.title3)
                    .foregroundStyle(service.modelState == .loaded ? Color.green : Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(service.activeModelLabel ?? service.selection.label)
                        .font(.subheadline.weight(.semibold))
                    Text(statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            if service.modelState == .loading {
                if let fraction = service.downloadFraction {
                    ProgressView("Download", value: fraction, total: 1)
                        .font(.caption)
                } else {
                    ProgressView().accessibilityLabel(statusText)
                }
            }
            if service.cachedModelBytes > 0 {
                Text("Cached models: \(ByteCountFormatter.string(fromByteCount: service.cachedModelBytes, countStyle: .file))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if service.modelState == .unloaded || service.modelState.isError {
                Button(service.modelState.isError ? "Retry model preparation" : "Prepare offline dictation") {
                    Task { await service.loadModel() }
                }
                .font(.subheadline.weight(.semibold))
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var statusText: String {
        switch service.modelState {
        case .unloaded: return "Record now. Your audio is saved while the model prepares."
        case .loading: return service.loadingProgress.isEmpty ? "Preparing offline dictation…" : service.loadingProgress
        case .loaded: return "Ready for on-device recognition"
        case .error(let message): return message
        }
    }
}

struct ModelChoices: View {
    let selection: ModelSelection
    let select: (ModelSelection) -> Void

    var body: some View {
        ForEach(ModelSelection.choices, id: \.label) { choice in
            Button {
                select(choice)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: selection == choice ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selection == choice ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(choice.label).font(.body.weight(.medium))
                        if choice.languageCodes.count > 5 {
                            Text("\(choice.languageCodes.count) languages")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            HStack(spacing: 8) {
                                ForEach(choice.languageCodes.compactMap(DictationLanguage.named)) { language in
                                    Text("✓ \(language.flag)").accessibilityLabel(language.name)
                                }
                            }
                            .font(.subheadline)
                        }
                    }
                    Spacer()
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == choice ? .isSelected : [])
        }
    }
}

struct DownloadedModelsSection: View {
    @ObservedObject var service: TranscriptionService
    let isBusy: Bool
    let requestDeletion: (DownloadedModel) -> Void

    var body: some View {
        Section {
            if service.downloadedModels.isEmpty {
                Text("No models downloaded yet")
                    .foregroundStyle(.secondary)
            }
            ForEach(service.downloadedModels) { model in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.selection.label).font(.body.weight(.medium))
                        Text(ByteCountFormatter.string(fromByteCount: model.bytes, countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if service.isModelInUse(model.selection) {
                        Text("In use")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else if service.deletingModel == model.selection {
                        ProgressView().accessibilityLabel("Deleting \(model.selection.label)")
                    } else {
                        Button(role: .destructive) {
                            requestDeletion(model)
                        } label: {
                            Image(systemName: "trash")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .disabled(isBusy || service.deletingModel != nil)
                        .accessibilityLabel("Delete \(model.selection.label)")
                    }
                }
                .frame(minHeight: 44)
            }
        } header: {
            Text("Downloaded models")
        } footer: {
            Text("Delete models you aren’t using to free storage. To delete the model in use, choose another model first. Select a deleted model to download it again.")
        }
    }
}

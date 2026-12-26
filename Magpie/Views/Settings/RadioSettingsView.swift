import AppKit
import SwiftUI

/// Native macOS Settings window (`⌘,`) for choosing the Radio music source
/// and configuring source-specific options.
struct RadioSettingsView: View {
    @Environment(ResolverPluginManager.self) private var sources
    @Environment(RadioCoordinator.self) private var radio
    @State private var isChecking = false
    @State private var checkResult: (ok: Bool, message: String)?

    var body: some View {
        @Bindable var sources = sources
        let selected = sources.selectedSource

        Form {
            Section {
                ForEach(sources.availableSources) { source in
                    sourceRow(source, isSelected: source.id == selected.id)
                }
            } header: {
                Text("Music Source")
            } footer: {
                if let missing = selected.missingDependency {
                    Label(missing, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if let error = selected.loadError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else {
                    Text("Used by Radio when recommended tracks aren't in your local library.")
                }
            }

            if !selected.settings.isEmpty {
                Section(selected.name) {
                    ForEach(selected.settings) { field in
                        settingRow(field, sourceID: selected.id)
                    }
                }
            }

            Section("Radio Behavior") {
                Toggle("Prefer local library tracks", isOn: $sources.preferLocalLibrary)
                if !selected.isPreviewOnly {
                    Toggle("Fall back to 30s previews when unavailable", isOn: $sources.allowPreviewFallback)
                }
            }

            Section {
                HStack(spacing: 10) {
                    Button("Check Connection") {
                        runCheck()
                    }
                    .disabled(isChecking)

                    if isChecking {
                        ProgressView()
                            .controlSize(.small)
                    } else if let checkResult {
                        Label(
                            checkResult.message,
                            systemImage: checkResult.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(checkResult.ok ? .green : .secondary)
                        .lineLimit(2)
                    }
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: sources.selectedSourceID) {
            checkResult = nil
        }
    }

    private func sourceRow(_ source: MusicSource, isSelected: Bool) -> some View {
        Button {
            guard !isSelected else { return }
            // Restarts running or failed radio sessions with the new source; otherwise just selects it.
            radio.switchSource(source.id)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: source.symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(source.name)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                        if source.missingDependency != nil {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                    if !source.subtitle.isEmpty {
                        Text(source.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(.rect)
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func settingRow(_ field: PluginManifest.SettingField, sourceID: String) -> some View {
        let binding = Binding<String>(
            get: { sources.settingValue(field.key, for: sourceID) },
            set: { sources.setSetting(field.key, value: $0, for: sourceID) }
        )

        VStack(alignment: .leading, spacing: 4) {
            switch field.controlKind {
            case .text:
                TextField(field.label, text: binding)
            case .password:
                SecureField(field.label, text: binding)
            case .boolean:
                Toggle(field.label, isOn: Binding(
                    get: { binding.wrappedValue == "true" },
                    set: { binding.wrappedValue = $0 ? "true" : "false" }
                ))
            case .select(let options):
                let defaultValue = options.first?.value ?? ""
                let pickerBinding = Binding<String>(
                    get: {
                        let current = binding.wrappedValue
                        return options.contains(where: { $0.value == current }) ? current : defaultValue
                    },
                    set: { binding.wrappedValue = $0 }
                )
                Picker(field.label, selection: pickerBinding) {
                    ForEach(options, id: \.value) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }
            }

            if let help = field.help, !help.isEmpty {
                HStack(spacing: 6) {
                    Text(help)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let link = field.link, let url = URL(string: link) {
                        Button("Learn More") { NSWorkspace.shared.open(url) }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }
        }
    }

    private func runCheck() {
        isChecking = true
        checkResult = nil
        Task {
            let outcome = await sources.verifySelectedSource()
            isChecking = false
            checkResult = outcome
        }
    }
}

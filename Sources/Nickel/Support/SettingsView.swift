import SwiftUI

/// Nickel's Settings window: Launch at login, Keep panel on top, and a
/// manual "Check for Updates…" row. Uses the System Settings visual idiom
/// (`.formStyle(.grouped)`) to read as native chrome rather than part of the
/// panel itself.
struct SettingsView: View {
    var sync: SyncController?

    @ViewState private var launchAtLogin = LaunchAtLogin.isEnabled
    @ViewState private var keepOnTop = PanelSettings.keepPanelOnTop
    @ViewState private var showMenuBarIcon = PanelSettings.showMenuBarIcon
    @ViewState private var markDoneOnCopy = PanelSettings.markDoneOnCopy
    @ViewState private var maxLiveNotes = PanelSettings.maxLiveNotes
    @ViewState private var autoArchive = PanelSettings.autoArchive
    @ViewState private var autoArchiveDays = PanelSettings.autoArchiveDays
    @ViewState private var captureKey = PanelSettings.captureKey
    @ViewState private var panelToggleKey = PanelSettings.panelToggleKey

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    var body: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        LaunchAtLogin.setEnabled(newValue)
                    }

                Toggle("Keep panel on top", isOn: $keepOnTop)
                    .onChange(of: keepOnTop) { _, newValue in
                        PanelSettings.keepPanelOnTop = newValue
                    }

                Toggle("Show menu bar icon", isOn: $showMenuBarIcon)
                    .onChange(of: showMenuBarIcon) { _, newValue in
                        PanelSettings.showMenuBarIcon = newValue
                    }

                Toggle("Mark notes as done when copied", isOn: $markDoneOnCopy)
                    .onChange(of: markDoneOnCopy) { _, newValue in
                        PanelSettings.markDoneOnCopy = newValue
                    }
            } footer: {
                Text("With the menu bar icon hidden, Nickel stays available via its hotkeys and the Dock.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("Notes in list") {
                    HStack(spacing: 6) {
                        TextField("Notes in list", value: $maxLiveNotes, format: .number)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 56)
                        Stepper("Notes in list", value: $maxLiveNotes, in: PanelSettings.maxLiveNotesRange, step: 10)
                            .labelsHidden()
                    }
                }
                .onChange(of: maxLiveNotes) { _, newValue in
                    PanelSettings.maxLiveNotes = newValue
                    // Out-of-range typing is clamped by the setting; show
                    // what was actually stored.
                    if PanelSettings.maxLiveNotes != newValue { maxLiveNotes = PanelSettings.maxLiveNotes }
                }
                // Another device can change these while the window is open.
                .onReceive(NotificationCenter.default.publisher(for: PanelSettings.maxLiveNotesDidChange)) { _ in
                    maxLiveNotes = PanelSettings.maxLiveNotes
                }
            } footer: {
                Text("Newly added and edited notes go to the top. Past this many, the oldest move to the Logbook.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Move old notes to Logbook", isOn: $autoArchive)
                    .onChange(of: autoArchive) { _, newValue in
                        PanelSettings.autoArchive = newValue
                    }

                LabeledContent("Days to keep") {
                    HStack(spacing: 6) {
                        TextField("Days to keep", value: $autoArchiveDays, format: .number)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 56)
                        Stepper("Days to keep", value: $autoArchiveDays, in: PanelSettings.autoArchiveDaysRange)
                            .labelsHidden()
                    }
                }
                .disabled(!autoArchive)
                .onChange(of: autoArchiveDays) { _, newValue in
                    PanelSettings.autoArchiveDays = newValue
                    if PanelSettings.autoArchiveDays != newValue { autoArchiveDays = PanelSettings.autoArchiveDays }
                }
                .onReceive(NotificationCenter.default.publisher(for: PanelSettings.autoArchiveDidChange)) { _ in
                    autoArchive = PanelSettings.autoArchive
                    autoArchiveDays = PanelSettings.autoArchiveDays
                }
            } footer: {
                Text("Each note moves this many days after it was created or last edited.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Capture", selection: $captureKey) {
                    ForEach(ModifierKey.allCases, id: \.self) { key in
                        Text(key.displayName).tag(key)
                    }
                }
                .onChange(of: captureKey) { _, newValue in
                    PanelSettings.captureKey = newValue
                }

                Picker("Show/hide panel", selection: $panelToggleKey) {
                    ForEach(ModifierKey.allCases, id: \.self) { key in
                        Text(key.displayName).tag(key)
                    }
                }
                .onChange(of: panelToggleKey) { _, newValue in
                    PanelSettings.panelToggleKey = newValue
                }
            } footer: {
                Text("Double-tap the chosen key from anywhere.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let sync, sync.status != .off {
                SyncSettingsSection(sync: sync)
            }

            Section {
                LabeledContent("Version", value: appVersion)

                HStack {
                    Spacer()
                    Button("Check for Updates…") {
                        UpdateChecker.check()
                    }
                }
            } footer: {
                Text("Updates are checked against Nickel's GitHub releases.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        // The ⋯ menu can flip Keep on Top while this window is open; follow
        // the shared setting so the two toggles never disagree.
        .onReceive(NotificationCenter.default.publisher(for: PanelSettings.keepOnTopDidChange)) { _ in
            keepOnTop = PanelSettings.keepPanelOnTop
        }
        .onReceive(NotificationCenter.default.publisher(for: PanelSettings.showMenuBarIconDidChange)) { _ in
            showMenuBarIcon = PanelSettings.showMenuBarIcon
        }
        // A swap-on-conflict (see `PanelSettings.captureKey`) changes both
        // keys from a single picker edit, so both must follow the shared
        // setting for the two pickers to never show the same key.
        .onReceive(NotificationCenter.default.publisher(for: PanelSettings.captureKeyDidChange)) { _ in
            captureKey = PanelSettings.captureKey
        }
        .onReceive(NotificationCenter.default.publisher(for: PanelSettings.panelToggleKeyDidChange)) { _ in
            panelToggleKey = PanelSettings.panelToggleKey
        }
        .frame(width: 360)
        .fixedSize()
    }
}

/// Shown only when sync is set up (see `SyncController`).
private struct SyncSettingsSection: View {
    @ObservedObject var sync: SyncController

    var body: some View {
        Section {
            LabeledContent("Sync") {
                HStack {
                    statusText
                    Button("Sync Now") { sync.syncNow() }
                }
            }
        } footer: {
            if case .failed(let message) = sync.status {
                Text("\(message) Your notes are saved on this Mac and will sync later.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var statusText: some View {
        switch sync.status {
        case .off, .waiting: Text("Connecting…")
        case .synced(let date): Text("Synced \(date, format: .dateTime.hour().minute())")
        case .failed: Text("Not synced")
        }
    }
}

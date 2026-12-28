import SwiftUI

struct ICloudSyncSection<Row: View>: View {
    @ObservedObject var sync: ICloudSync
    let syncLabel: Row
    let apiKeyLabel: Row
    @State private var pendingAccount: CloudAccount?

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { sync.isEnabled }, set: { enabled in
                if enabled && sync.status == .accountChanged {
                    pendingAccount = sync.accountForConfirmation
                } else {
                    sync.setEnabled(enabled)
                }
            })) {
                syncLabel
            }
            .accessibilityIdentifier("iCloudSyncToggle")
            .alert("Sync with the current iCloud account?", isPresented: Binding(
                get: { pendingAccount != nil },
                set: { if !$0 { pendingAccount = nil } }
            ), presenting: pendingAccount) { account in
                Button("Sync with this account") { sync.confirmAccountChange(account) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This shares the settings, vocabulary and snippets on this iPhone with the current iCloud account. API key sharing will remain off.")
            }

            Toggle(isOn: Binding(get: { sync.includesAPIKeys }, set: { sync.setIncludesAPIKeys($0) })) {
                apiKeyLabel
            }
            .disabled(!sync.isEnabled)
            .accessibilityIdentifier("iCloudSyncAPIKeysToggle")

            if let message = statusMessage {
                Label(message.text, systemImage: message.icon)
                    .font(.footnote)
                    .foregroundStyle(message.isWarning ? Color.orange : Color.secondary)
                    .accessibilityIdentifier("iCloudSyncStatus")
            }
        } header: {
            Text("iCloud")
        } footer: {
            Text(footer)
        }
    }

    private var statusMessage: (text: String, icon: String, isWarning: Bool)? {
        switch sync.status {
        case .off:
            return nil
        case .active:
            return ("Syncing in the background", "checkmark.icloud", false)
        case .accountChanged:
            return ("The iCloud account changed. Sync is off. Sign in to the account you want to use and turn sync back on to confirm.", "icloud.slash", true)
        case .unavailable:
            return ("iCloud is unavailable. Sign in to iCloud and turn on iCloud Drive in the Settings app. Sync resumes automatically.", "icloud.slash", true)
        case .quotaExceeded:
            return ("Some preferences are too large for iCloud and stay on this iPhone.", "exclamationmark.icloud", true)
        case .keychainError:
            return ("iCloud Keychain couldn't be updated. Murmur will try again.", "exclamationmark.triangle", true)
        }
    }

    private var footer: String {
        if sync.isEnabled {
            return "Turning sync off keeps your current settings on this iPhone. API keys are shared only through iCloud Keychain."
        }
        return "Save and restore your settings, vocabulary and snippets with this iPhone's iCloud account. On-device models and history stay on this iPhone."
    }
}

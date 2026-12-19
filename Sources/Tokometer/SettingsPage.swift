import ServiceManagement
import SwiftUI

/// Settings, shown in the panel in place of the models.
struct SettingsPage: View {
    @Environment(Store.self) private var store
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    let back: () -> Void

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 8) {
            Button(action: back) {
                Label("Settings", systemImage: "chevron.left").font(.headline).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Back to the models")

            Toggle("Model name in menu bar", isOn: $store.showModelInBar)
            Toggle("Launch at login", isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { _, on in
                    guard on != (SMAppService.mainApp.status == .enabled) else { return }
                    do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
                    catch { launchAtLogin = SMAppService.mainApp.status == .enabled }
                }

            Text("Show tools").font(.caption).foregroundStyle(.secondary).padding(.top, 4)
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                      alignment: .leading, spacing: 8) {
                ForEach(store.health) { h in
                    Toggle(h.source.label, isOn: Binding(
                        get: { !store.hidden.contains(h.source) },
                        set: { if $0 { store.hidden.remove(h.source) } else { store.hidden.insert(h.source) } }))
                }
            }
        }
        .toggleStyle(.checkbox)
    }
}

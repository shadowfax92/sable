import SableCore
import SwiftUI

/// The menu and reload button shared by the catalog-fed model pickers. It owns
/// loading: the provider's list is requested whenever the menu is on screen,
/// the list is idle and `canChoose` says the provider can be asked.
///
/// The list only fills the menu. A stored slug is never changed here, and one
/// the list omits stays selected (see `ModelMenuEntry.entries`).
private struct CatalogModelMenu: View {
    @EnvironmentObject private var model: MainWindowModel
    let provider: GenerationProvider
    @Binding var selection: String?
    /// Title of the row that stores no model.
    let defaultTitle: String
    /// Whether the provider can list models right now: a plan-enabled ChatGPT
    /// connection, or a saved key.
    let canChoose: Bool

    var body: some View {
        let catalog = model.modelCatalog(for: provider)

        HStack(spacing: 6) {
            Picker("Model", selection: $selection) {
                ForEach(ModelMenuEntry.entries(catalog: catalog, selected: selection, defaultTitle: defaultTitle)) { entry in
                    Text(entry.title).tag(entry.slug)
                }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(!canChoose)

            if catalog == .loading {
                ProgressView().controlSize(.small)
            } else {
                Button {
                    model.onRefreshModels?(provider)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Reload models")
                .disabled(!canChoose)
            }
        }
        // Three ways the menu can become loadable while it's on screen: it
        // appears, the provider becomes usable (plan usage, a saved key), or the
        // coordinator resets the catalog to `.idle` in a later main-actor turn
        // (account or key change, cache invalidation).
        // `requestModelCatalogIfNeeded` sends only while idle, so loading and
        // failed catalogs wait for an explicit ↻.
        .onAppear { requestCatalog() }
        .onChange(of: canChoose) { _ in requestCatalog() }
        .onChange(of: catalog == .idle) { _ in requestCatalog() }
    }

    private func requestCatalog() {
        if canChoose { model.requestModelCatalogIfNeeded(provider) }
    }
}

/// Model menu for ChatGPT, fed by the account catalog the coordinator loads.
/// Used for the app-wide choice in Settings and a mode's override in Modes.
/// Only a plan-enabled connection can pick a model; otherwise the menu is
/// disabled and the caption says why.
struct ChatGPTModelPicker: View {
    @EnvironmentObject private var model: MainWindowModel
    @Binding var selection: String?
    let defaultTitle: String

    var body: some View {
        let connection = ChatGPTConnectionPresentation(
            status: model.connectionStatus,
            activity: model.connectionActivity,
            issue: model.connectionIssue
        )

        LabeledContent {
            CatalogModelMenu(provider: .chatGPT, selection: $selection, defaultTitle: defaultTitle,
                             canChoose: connection.canChooseModel)
        } label: {
            Text("Model")
            caption(connection: connection, catalog: model.modelCatalog(for: .chatGPT))
        }
    }

    @ViewBuilder
    private func caption(connection: ChatGPTConnectionPresentation, catalog: ModelCatalogState) -> some View {
        if !connection.canChooseModel {
            Text(connection.phase == .usageSharingOff ? "Enable usage sharing to choose a model" : "Sign in to choose a model")
        } else if case .failed(let message) = catalog {
            Text("Couldn't load models. \(message)")
                .foregroundStyle(Theme.Palette.warn)
        } else {
            HStack(spacing: 4) {
                Text("Using ChatGPT plan ·")
                Link("Manage usage", destination: ChatGPTLinks.manageUsage)
            }
        }
    }
}

/// Model menu for OpenCode, fed by the list the saved key can use. Used for the
/// app-wide choice in Settings and a mode's override in Modes.
///
/// OpenCode has no automatic choice, so the row that stores no model reads
/// "Choose a model…" and a run without one stops before any request. Listing
/// needs the key, which is entered in Settings.
struct OpenCodeModelPicker: View {
    @EnvironmentObject private var model: MainWindowModel
    @Binding var selection: String?

    var body: some View {
        let hasKey = model.apiKey(for: .openCode).isSaved

        LabeledContent {
            CatalogModelMenu(provider: .openCode, selection: $selection, defaultTitle: "Choose a model…",
                             canChoose: hasKey)
        } label: {
            Text("Model")
            if !hasKey {
                Text("Save an OpenCode key in Settings to choose a model")
            } else if case .failed(let message) = model.modelCatalog(for: .openCode) {
                Text("Couldn't load models. \(message)")
                    .foregroundStyle(Theme.Palette.warn)
            } else {
                Text("Billed to your OpenCode balance.")
            }
        }
    }
}

/// OpenRouter model slug. Empty stores nil, which uses Sable's default model.
struct OpenRouterModelField: View {
    @Binding var selection: String?

    var body: some View {
        LabeledContent {
            TextField(
                "Model",
                text: Binding(
                    get: { selection ?? "" },
                    set: { value in
                        let slug = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        selection = slug.isEmpty ? nil : slug
                    }
                ),
                prompt: Text(DirectGenerationModelCatalog.defaultOpenRouterModel)
            )
            .labelsHidden()
            .font(.system(size: 12, design: .monospaced))
            .frame(width: 240)
        } label: {
            Text("Model")
            Text("Billed to your OpenRouter account.")
        }
    }
}

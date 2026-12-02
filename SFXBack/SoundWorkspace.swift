import SwiftUI
import UniformTypeIdentifiers

struct SoundWorkspace: View {
    private enum Page: CaseIterable, Identifiable {
        case overview, library, advanced

        var id: Self { self }

        var title: LocalizedStringKey {
            switch self {
            case .overview: "概览"
            case .library: "音效库"
            case .advanced: "高级工具"
            }
        }

        var symbol: String {
            switch self {
            case .overview: "waveform"
            case .library: "music.note.list"
            case .advanced: "slider.horizontal.3"
            }
        }
    }

    let diagnostics: DiagnosticsModel
    let fileMoves: FileMoveSounds
    let alertReplacement: AlertReplacement
    @Binding var packPath: String

    @State private var selection: Page? = .overview
    @State private var pack: SoundPack?
    @State private var selectedPackSound: URL?
    @State private var singleSound: URL?
    @State private var showingPackPicker = false
    @State private var packError: String?

    var body: some View {
        let page = selection ?? .overview
        NavigationSplitView {
            List(Page.allCases, selection: $selection) { item in
                Label(item.title, systemImage: item.symbol)
                    .tag(item)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 145, ideal: 164, max: 205)
        } detail: {
            pageContent(page)
                .navigationTitle(page.title)
        }
        .navigationSplitViewStyle(.balanced)
        .fileImporter(isPresented: $showingPackPicker, allowedContentTypes: [.folder]) { result in
            do {
                let folder = try result.get()
                try loadPack(folder)
                packPath = folder.path(percentEncoded: false)
            } catch {
                packError = "无法打开音效包。\(error.localizedDescription)"
            }
        }
        .task(id: packPath) {
            guard !packPath.isEmpty else { return }
            let folder = URL(filePath: packPath, directoryHint: .isDirectory).standardizedFileURL
            guard pack?.folder != folder else { return }
            do {
                try loadPack(folder)
            } catch {
                packError = "无法打开上次使用的音效包，请重新选择。"
            }
        }
    }

    @ViewBuilder
    private func pageContent(_ page: Page) -> some View {
        switch page {
        case .overview:
            overview
        case .library:
            Form {
                SoundPreviewSection(
                    pack: pack, alertReplacement: alertReplacement, packError: packError, choosePack: choosePack,
                    selectedPackSound: $selectedPackSound, singleSound: $singleSound
                )
            }
            .formStyle(.grouped)
        case .advanced:
            Form {
                FileMoveSection(model: fileMoves, diagnostics: diagnostics, packPath: packPath)
                DiagnosticsSection(model: diagnostics)
            }
            .formStyle(.grouped)
            .onDisappear {
                if !diagnostics.isReplacing {
                    diagnostics.stop()
                }
            }
        }
    }

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("经典系统音效")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("换回访达、截屏和废纸篓等场景的经典声音。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                InterfaceReplacementSection(model: diagnostics, packURL: pack?.folder, choosePack: choosePack)

                VStack(alignment: .leading, spacing: 12) {
                    Text("声音设置")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    HStack(spacing: 12) {
                        Image(systemName: "folder")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .frame(width: 26)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("音效包").font(.headline)
                            if let pack {
                                Text(pack.folder.lastPathComponent)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            } else {
                                Text("尚未选择音效包").foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 12)
                        if pack != nil {
                            Button("更换…", action: choosePack)
                                .accessibilityLabel("更换音效包")
                            Button("试听") { selection = .library }
                                .accessibilityLabel("试听音效包")
                        }
                    }
                    if let packError {
                        Label(packError, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                    HStack(spacing: 12) {
                        Image(systemName: "bell")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .frame(width: 26)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("系统提示音").font(.headline)
                            if let name = alertReplacement.activeName {
                                Text(name).foregroundStyle(.secondary).lineLimit(2)
                            } else {
                                Text("可在音效库中选择").foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 12)
                        Button("管理") { selection = .library }
                            .accessibilityLabel("管理系统提示音")
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 24)
            .frame(maxWidth: 700)
            .frame(maxWidth: .infinity)
        }
    }

    private func choosePack() {
        showingPackPicker = true
    }

    private func loadPack(_ folder: URL) throws {
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        let openedPack = try SoundPack(folder: folder)
        pack = openedPack
        selectedPackSound = openedPack.sounds.first?.url
        singleSound = nil
        packError = nil
    }
}

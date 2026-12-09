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
    let soundPacks: SoundPackSelection

    @State private var selection: Page? = .overview
    @State private var selectedPackSound: URL?
    @State private var singleSound: URL?
    @State private var showingPackPicker = false
    @State private var pickerError: String?

    private var pack: SoundPack? { soundPacks.pack }
    private var packError: String? { pickerError ?? soundPacks.errorMessage }
    private var packName: String? {
        guard let pack else { return nil }
        return soundPacks.isUsingBuiltIn ? String(localized: "内置复古音效包") : pack.folder.lastPathComponent
    }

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
                pickerError = nil
                soundPacks.importPack(folder)
                if soundPacks.errorMessage == nil { resetPreviewSelection() }
            } catch {
                pickerError = "无法打开音效包。\(error.localizedDescription)"
            }
        }
        .onChange(of: pack?.folder, initial: true) { resetPreviewSelection() }
    }

    @ViewBuilder
    private func pageContent(_ page: Page) -> some View {
        switch page {
        case .overview:
            overview
        case .library:
            library
        case .advanced:
            Form {
                FileMoveSection(model: fileMoves, diagnostics: diagnostics, packPath: soundPacks.customPath)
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

    private var library: some View {
        Form {
            SoundPreviewSection(
                pack: pack, packName: packName, alertReplacement: alertReplacement, packError: packError,
                choosePack: choosePack, canRestoreBuiltIn: soundPacks.canRestoreBuiltIn, restoreBuiltIn: restoreBuiltIn,
                selectedPackSound: $selectedPackSound, singleSound: $singleSound
            )
        }
        .formStyle(.grouped)
    }

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("经典系统音效")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("为访达、截屏和废纸篓等场景换上复古音效。")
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
                            if let packName {
                                Text(packName)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            } else {
                                Text("尚未选择音效包").foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 12)
                        if pack != nil {
                            if soundPacks.canRestoreBuiltIn {
                                Button("使用内置包", action: restoreBuiltIn)
                            }
                            Button("导入…", action: choosePack)
                                .accessibilityLabel("导入音效包")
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

    private func restoreBuiltIn() {
        pickerError = nil
        soundPacks.restoreBuiltIn()
    }

    private func resetPreviewSelection() {
        selectedPackSound = pack?.sounds.first?.url
        singleSound = nil
    }
}

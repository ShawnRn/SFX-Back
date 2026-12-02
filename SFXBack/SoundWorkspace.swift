import SwiftUI
import UniformTypeIdentifiers

struct SoundWorkspace: View {
    private enum Page {
        case overview, library, advanced
    }

    let diagnostics: DiagnosticsModel
    let fileMoves: FileMoveSounds
    let alertReplacement: AlertReplacement
    @Binding var packPath: String

    @State private var page = Page.overview
    @State private var pack: SoundPack?
    @State private var selectedPackSound: URL?
    @State private var singleSound: URL?
    @State private var showingPackPicker = false
    @State private var packError: String?

    var body: some View {
        VStack(spacing: 0) {
            navigationBar
            Divider()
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
                    if !diagnostics.isReplacing { diagnostics.stop() }
                }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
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

    private var navigationBar: some View {
        HStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                Text("SFX Back")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Color.clear
            }
            .padding(.leading, 84)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .accessibilityHidden(true)

            Picker("页面", selection: $page) {
                Text("概览").tag(Page.overview)
                Text("音效库").tag(Page.library)
                Text("高级工具").tag(Page.advanced)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("页面")
            .controlSize(.large)
            .fixedSize()

            Color.clear
                .frame(minWidth: 0, maxWidth: .infinity)
                .accessibilityHidden(true)
        }
        .frame(height: 32)
        .padding(.bottom, 10)
        .background {
            Rectangle()
                .fill(.background)
                .gesture(WindowDragGesture())
        }
    }

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 14) {
                    Image(systemName: "waveform")
                        .font(.title)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 52, height: 52)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 13))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("经典系统音效")
                            .font(.largeTitle.bold())
                            .accessibilityAddTraits(.isHeader)
                        Text("为访达文件操作、截屏和废纸篓等场景换回经典声音。")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                InterfaceReplacementSection(model: diagnostics, packURL: pack?.folder, choosePack: choosePack)

                VStack(spacing: 12) {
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
                            Button("试听") { page = .library }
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
                        Button("管理") { page = .library }
                            .accessibilityLabel("管理系统提示音")
                    }
                }
                .padding(.horizontal, 4)
            }
            .padding(.horizontal, 28)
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

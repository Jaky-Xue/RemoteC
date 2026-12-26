import SwiftUI
import UniformTypeIdentifiers

/// Native iPad <-> Windows bidirectional file browser, downloader, and uploader.
struct FileManagerSheet: View {
    let connection: ActiveConnection
    let onToast: (String) -> Void

    @State private var quickRoots: [FileRootEntry] = []
    @State private var drives: [FileRootEntry] = []
    @State private var currentPath = ""
    @State private var parentPath: String?
    @State private var entries: [RemoteFileEntry] = []
    @State private var isLoading = false
    @State private var errorMsg: String?
    @State private var showUploader = false
    @State private var shareFileURL: IdentifiableURL?

    @Environment(\.dismiss) private var dismiss

    private var api: RemoteAPIClient { RemoteAPIClient(connection: connection) }
    private let sheetBg = Color(red: 0.032, green: 0.048, blue: 0.095)
    private let cardBg = Color(red: 0.075, green: 0.108, blue: 0.195)
    private let brandBlue = Color(red: 0.024, green: 0.529, blue: 0.996)

    var body: some View {
        NavigationStack {
            ZStack {
                sheetBg.ignoresSafeArea()

                VStack(spacing: 12) {
                    // Quick roots & drives bar
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(quickRoots + drives) { root in
                                Button {
                                    loadDir(root.path)
                                } label: {
                                    Text(root.name)
                                        .font(.caption.bold())
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(
                                            currentPath == root.path ? brandBlue : Color.white.opacity(0.08),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(.white)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                    }

                    // Breadcrumb + Up + Upload bar
                    HStack(spacing: 10) {
                        if let parent = parentPath {
                            Button {
                                loadDir(parent)
                            } label: {
                                Image(systemName: "arrow.up.left")
                                    .font(.subheadline.bold())
                                    .frame(width: 36, height: 36)
                                    .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                                    .foregroundStyle(.white)
                            }
                        }

                        Text(currentPath.isEmpty ? "正在加载目录..." : currentPath)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.76))
                            .lineLimit(1)
                            .truncationMode(.head)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Button {
                            showUploader = true
                        } label: {
                            Label("上传到电脑", systemImage: "square.and.arrow.up.fill")
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .background(brandBlue, in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(.white)
                        }
                        .disabled(currentPath.isEmpty)
                    }
                    .padding(.horizontal, 16)

                    if let err = errorMsg {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 16)
                    }

                    if isLoading {
                        Spacer()
                        ProgressView().tint(.white)
                        Spacer()
                    } else {
                        List {
                            ForEach(entries) { item in
                                Button {
                                    if item.is_dir {
                                        loadDir(item.path)
                                    } else {
                                        download(item)
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: item.is_dir ? "folder.fill" : "doc.fill")
                                            .font(.title3)
                                            .foregroundStyle(item.is_dir ? brandBlue : Color.white.opacity(0.7))
                                            .frame(width: 28)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.name)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                            if !item.is_dir {
                                                Text(formatSize(item.size))
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(Color.white.opacity(0.5))
                                            }
                                        }
                                        Spacer()
                                        Image(systemName: item.is_dir ? "chevron.right" : "arrow.down.circle.fill")
                                            .foregroundStyle(Color.white.opacity(0.45))
                                    }
                                    .padding(.vertical, 4)
                                }
                                .listRowBackground(cardBg)
                            }
                        }
                        .scrollContentBackground(.hidden)
                        .listStyle(.insetGrouped)
                    }
                }
                .padding(.top, 10)
            }
            .navigationTitle("电脑文件互传")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
            .onAppear { loadInitial() }
            .fileImporter(isPresented: $showUploader, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let fileURL = urls.first {
                    upload(fileURL)
                }
            }
            .sheet(item: $shareFileURL) { item in
                ActivityShareSheet(items: [item.url])
            }
        }
    }

    private func loadInitial() {
        Task {
            do {
                let roots = try await api.listFileRoots()
                await MainActor.run {
                    quickRoots = roots.quick
                    drives = roots.drives
                }
                loadDir(roots.quick.first?.path ?? "")
            } catch {
                await MainActor.run { errorMsg = error.localizedDescription }
            }
        }
    }

    private func loadDir(_ path: String) {
        isLoading = true
        errorMsg = nil
        Task {
            do {
                let list = try await api.listDirectory(path: path)
                await MainActor.run {
                    currentPath = list.path
                    parentPath = list.parent
                    entries = list.items
                    isLoading = false
                }
            } catch {
                await MainActor.run {
                    errorMsg = error.localizedDescription
                    isLoading = false
                }
            }
        }
    }

    private func download(_ item: RemoteFileEntry) {
        onToast("正在下载 \(item.name)...")
        Task {
            do {
                let localURL = try await api.downloadFile(remotePath: item.path, filename: item.name)
                await MainActor.run {
                    shareFileURL = IdentifiableURL(url: localURL)
                }
            } catch {
                await MainActor.run { errorMsg = error.localizedDescription }
            }
        }
    }

    private func upload(_ url: URL) {
        onToast("正在上传 \(url.lastPathComponent)...")
        Task {
            do {
                try await api.uploadFile(localURL: url, remoteDir: currentPath)
                await MainActor.run {
                    onToast("✓ 已上传至电脑")
                    loadDir(currentPath)
                }
            } catch {
                await MainActor.run { errorMsg = error.localizedDescription }
            }
        }
    }

    private func formatSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

private struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

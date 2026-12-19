import AppKit
import RepoCommonsCore
import SwiftUI

@main
struct RepoCommonsApp: App {
    @State private var store = Store()

    init() {
        if let i = CommandLine.arguments.firstIndex(of: "--render-icon"), i + 1 < CommandLine.arguments.count {
            do { try renderIcon(to: CommandLine.arguments[i + 1]); exit(0) } catch { print(error); exit(1) }
        }
        // Lets `swift run` (no .app bundle) show a regular window and Dock icon.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.applicationIconImage = appIcon
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        Window("repo-commons", id: "main") {
            ContentView().environment(store).frame(minWidth: 800, minHeight: 400)
        }
    }
}

struct Repo: Identifiable {
    let url: URL
    let folder: URL
    var status: RepoStatus?
    var result: String?
    var failed = false
    var busy = false
    var id: URL { url }
    var name: String { url.lastPathComponent }
    var isDirty: Bool { status?.isDirty ?? false }
    var hasUnpushed: Bool { status?.hasUnpushed ?? false }

    // Sort keys for the table columns (missing values sort first).
    var branchKey: String { status?.branch ?? "" }
    var changesKey: Int { status?.changes ?? 0 }
    var aheadKey: Int { status?.ahead ?? 0 }
    var resultKey: String { result ?? "" }
    var lastCommitKey: Date { status?.lastCommit ?? .distantPast }
}

enum Op: String { case fetch, pull, push }

@MainActor @Observable
final class Store {
    private(set) var folders = (UserDefaults.standard.stringArray(forKey: "folders") ?? []).map { URL(fileURLWithPath: $0) }
    private(set) var repos: [Repo] = []
    private(set) var running = false
    /// A refresh asked for while busy (e.g. a folder added mid-batch) runs when the current work ends.
    private var refreshQueued = false
    /// Paths of repos the user chose to ignore: hidden from the dashboard and skipped by batch fetch/pull.
    private(set) var ignored = Set(UserDefaults.standard.stringArray(forKey: "ignored") ?? [])

    func isIgnored(_ url: URL) -> Bool { ignored.contains(url.path) }

    /// Copies the pending-work report of one folder, or of all folders when nil (ignored repos excluded).
    func copyReport(for folder: URL?) {
        let repos = repos.compactMap { repo in
            (folder == nil || repo.folder == folder) && !isIgnored(repo.url) ? (url: repo.url, status: repo.status) : nil
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pendingReport(scope: folder?.path ?? "todas as pastas", repos: repos), forType: .string)
    }

    /// Copies a snapshot of every non-ignored repo, clean ones included.
    func copyContext() {
        let repos = repos.filter { !isIgnored($0.url) }.map { (url: $0.url, status: $0.status) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(contextReport(repos: repos), forType: .string)
    }

    /// Opens Terminal running `agent` (claude or codex) with the context report and a triage prompt, in the
    /// deepest folder holding every repo so the agent can reach all of them. With `repo`, only that repo, in
    /// its own folder, and `context` (the "Sobre" text) instead of the all-repos report.
    func manage(with agent: String, repo: URL? = nil, context: String? = nil) {
        let urls = repo.map { [$0] } ?? repos.filter { !isIgnored($0.url) }.map(\.url)
        let prompt = """
        Abaixo está o estado dos meus repositórios git. Para cada repo com trabalho pendente (mudanças não \
        commitadas ou commits não enviados), investigue o que está pendente (git status, git diff, git log) e \
        recomende o que fazer: descartar, terminar, commitar, corrigir, enviar etc. Não altere nada ainda: \
        apresente as recomendações repo a repo para eu decidir.\(agent == "claude" ? """
         Para cada decisão, use a ferramenta AskUserQuestion: uma pergunta por repo, com as ações possíveis \
        como opções e a sua recomendação primeiro. Só aja depois da minha resposta.
        """ : "")


        """ + (context ?? contextReport(repos: repos.filter { !isIgnored($0.url) }.map { (url: $0.url, status: $0.status) }))
        let dir = commonAncestor(of: urls) ?? FileManager.default.homeDirectoryForCurrentUser
        let id = UUID().uuidString
        let promptURL = FileManager.default.temporaryDirectory.appendingPathComponent("rc-\(id).txt")
        let scriptURL = FileManager.default.temporaryDirectory.appendingPathComponent("rc-\(id).command")
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        // Terminal runs a .command in the user's login shell environment, so the agent is found on their PATH.
        let script = """
        #!/bin/sh
        rm -f "$0"
        cd \(quote(dir.path)) || exit 1
        p=$(cat \(quote(promptURL.path))); rm -f \(quote(promptURL.path))
        exec \(agent) "$p"

        """
        do {
            try prompt.write(to: promptURL, atomically: true, encoding: .utf8)
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        } catch { return }
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        NSWorkspace.shared.open([scriptURL], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }

    func setIgnored(_ urls: Set<URL>, _ value: Bool) {
        for url in urls {
            if value { ignored.insert(url.path) } else { ignored.remove(url.path) }
        }
        UserDefaults.standard.set(ignored.sorted(), forKey: "ignored")
    }

    func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Adicionar"
        guard panel.runModal() == .OK else { return }
        folders += panel.urls.filter { !folders.contains($0) }
        save()
        Task { await refresh() }
    }

    func remove(_ folder: URL) {
        folders.removeAll { $0 == folder }
        repos.removeAll { $0.folder == folder }
        save()
    }

    private func save() { UserDefaults.standard.set(folders.map(\.path), forKey: "folders") }

    /// Rescans folders and reloads every repo's status. Keeps the last fetch/pull result per repo.
    func refresh() async {
        guard !running else { refreshQueued = true; return }
        running = true
        let previous = Dictionary(repos.map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<URL>() // a repo under two nested root folders is listed once
        repos = folders.flatMap { folder in
            Git.repos(in: folder).filter { seen.insert($0).inserted }.map { url in
                var repo = previous[url] ?? Repo(url: url, folder: folder)
                repo.busy = true
                return repo
            }
        }
        await Git.batch(repos.map(\.url)) { url in
            do {
                let status = try await Git.status(of: url)
                await self.update(url) {
                    $0.status = status
                    if $0.failed { $0.result = nil; $0.failed = false }
                }
            } catch {
                // Drop the cached status: stale counts must not look current or reach a report.
                await self.update(url) { $0.status = nil; $0.result = Self.message(error); $0.failed = true }
            }
        }
        await finish()
    }

    private func finish() async {
        running = false
        if refreshQueued { refreshQueued = false; await refresh() }
    }

    /// Batch op over a folder, or every folder when nil, skipping ignored repos.
    func run(_ op: Op, in folder: URL?) async {
        await run(op, on: repos.filter { (folder == nil || $0.folder == folder) && !isIgnored($0.url) }.map(\.url))
    }

    func run(_ op: Op, on targets: [URL]) async {
        guard !running else { return }
        running = true
        for url in targets { update(url) { $0.busy = true } }
        await Git.batch(targets) { url in
            var result = "\(op.rawValue) ok", failed = false
            do {
                switch op {
                case .fetch: try await Git.fetch(url)
                case .pull: try await Git.pull(url)
                case .push: try await Git.push(url)
                }
            } catch {
                result = Self.message(error)
                failed = true
            }
            var status: RepoStatus?
            do { status = try await Git.status(of: url) } catch {
                if !failed { result = Self.message(error); failed = true }
            }
            await self.update(url) { [status] in
                $0.result = result
                $0.failed = failed
                $0.status = status
            }
        }
        await finish()
    }

    private func update(_ url: URL, _ change: (inout Repo) -> Void) {
        guard let i = repos.firstIndex(where: { $0.url == url }) else { return }
        change(&repos[i])
        repos[i].busy = false
    }

    private nonisolated static func message(_ error: Error) -> String {
        (error as? GitError)?.message ?? error.localizedDescription
    }
}

enum Scope: Hashable { case all, folder(URL), ignored }

/// Sidebar row whose icon carries the brand orange instead of the system accent.
struct BrandLabel: View {
    let title: String
    let icon: String
    var body: some View {
        Label { Text(title) } icon: { Image(systemName: icon).foregroundStyle(Color.brand) }
    }
}

struct ContentView: View {
    @Environment(Store.self) private var store
    @State private var scope: Scope? = .all
    @State private var selection = Set<URL>()
    @State private var onlyDirty = false
    @State private var onlyUnpushed = false
    @State private var sortOrder = [KeyPathComparator(\Repo.name)]
    @State private var query = ""
    @State private var about: Repo?

    private var folder: URL? {
        if case .folder(let url) = scope { return url }
        return nil
    }

    /// Matches name, full path or branch. A search spans every folder, not just the selected one.
    private func matches(_ repo: Repo) -> Bool {
        query.isEmpty || [repo.url.path, repo.status?.branch ?? ""].contains { $0.localizedStandardContains(query) }
    }

    private var visible: [Repo] {
        store.repos.filter {
            guard matches($0) else { return false }
            if scope == .ignored { return store.isIgnored($0.url) }
            return !store.isIgnored($0.url)
                && (folder == nil || !query.isEmpty || $0.folder == folder)
                && (!onlyDirty || $0.isDirty)
                && (!onlyUnpushed || $0.hasUnpushed)
        }
        .sorted(using: sortOrder)
    }

    private var ignoredCount: Int { store.repos.filter { store.isIgnored($0.url) }.count }

    var body: some View {
        NavigationSplitView {
            List(selection: $scope) {
                BrandLabel(title: "Todas", icon: "square.stack.3d.up")
                    .tag(Scope.all)
                    .contextMenu { batchMenu(for: nil) }
                Section("Pastas") {
                    ForEach(store.folders, id: \.self) { folder in
                        BrandLabel(title: folder.lastPathComponent, icon: "folder")
                            .help(folder.path)
                            .tag(Scope.folder(folder))
                            .contextMenu {
                                batchMenu(for: folder)
                                Divider()
                                Button("Remover") {
                                    if scope == .folder(folder) { scope = .all }
                                    store.remove(folder)
                                }
                            }
                    }
                }
                if ignoredCount > 0 {
                    Section {
                        BrandLabel(title: "Ignorados", icon: "eye.slash")
                            .badge(ignoredCount)
                            .tag(Scope.ignored)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button { store.copyContext() } label: {
                        Label { Text("Exportar Contexto") } icon: { Image(systemName: "doc.on.clipboard").foregroundStyle(Color.brand) }
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.borderless)
                    .help("Copia o estado de todos os repos (exceto ignorados), para colar num coding agent")
                    AgentMenu { store.manage(with: $0) }
                    .help("Abre um coding agent no Terminal com o contexto, para decidir o que fazer em cada repo pendente")
                }
                .padding(10)
                .disabled(store.repos.isEmpty)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
            .onChange(of: ignoredCount) { if ignoredCount == 0, scope == .ignored { scope = .all } }
        } detail: {
            if store.folders.isEmpty {
                ContentUnavailableView {
                    Label("Nenhuma pasta", systemImage: "folder.badge.plus")
                } description: {
                    Text("Adicione pastas que contêm repositórios git.")
                } actions: {
                    Button("Adicionar pasta…") { store.addFolders() }
                }
            } else {
                VStack(spacing: 0) {
                    // Own row under the toolbar instead of .searchable, which squeezes into the toolbar's width.
                    HStack(spacing: 8) {
                        HStack {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("Buscar", text: $query, prompt: Text("Buscar por repo, caminho ou branch"))
                                .textFieldStyle(.plain)
                                .onExitCommand { query = "" }
                            if !query.isEmpty {
                                Button("Limpar", systemImage: "xmark.circle.fill") { query = "" }
                                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                        Toggle("Só sujos", isOn: $onlyDirty).toggleStyle(.button)
                        Toggle("Só unpushed", isOn: $onlyUnpushed).toggleStyle(.button)
                    }
                    .padding(10)
                    Divider()
                    table
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Image(nsImage: appIcon).resizable().frame(width: 24, height: 24).accessibilityHidden(true)
            }
            ToolbarItemGroup {
                Button("Adicionar pasta", systemImage: "folder.badge.plus") { store.addFolders() }
                Group {
                    Button("Atualizar", systemImage: "arrow.clockwise") { Task { await store.refresh() } }
                        .keyboardShortcut("r")
                    Button("Fetch", systemImage: "arrow.down.circle") { Task { await store.run(.fetch, in: folder) } }
                        .help(folder == nil ? "Fetch em todos os repos" : "Fetch nos repos desta pasta")
                    Button("Pull", systemImage: "arrow.down.to.line") { Task { await store.run(.pull, in: folder) } }
                        .help(folder == nil ? "Pull (ff-only) em todos os repos" : "Pull (ff-only) nos repos desta pasta")
                }
                .disabled(store.running || scope == .ignored)
            }
        }
        .task { await store.refresh() }
        .sheet(item: $about) { AboutSheet(repo: $0) }
    }

    private var table: some View {
        let visible = visible
        return Table(visible, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Repo", value: \.name) { repo in
                HStack {
                    Text(repo.name)
                    if repo.busy { ProgressView().controlSize(.small) }
                }
            }
            TableColumn("Branch", value: \.branchKey) { repo in
                if let s = repo.status {
                    let noUpstream = s.branch != nil && !s.hasUpstream
                    Text((s.branch ?? "(detached)") + (noUpstream ? "  · sem upstream" : ""))
                        .foregroundStyle(noUpstream ? Color.orange : .primary)
                }
            }
            TableColumn("Mudanças", value: \.changesKey) { repo in
                if let s = repo.status, s.changes > 0 {
                    Text("\(s.changes)")
                        .foregroundStyle(.orange)
                        .help("\(s.staged) staged · \(s.modified) modified · \(s.untracked) untracked")
                }
            }
            .width(70)
            TableColumn("↑ ↓", value: \.aheadKey) { repo in
                if let s = repo.status {
                    Text("↑\(s.ahead) ↓\(s.behind)")
                        .foregroundStyle(s.ahead > 0 ? .orange : .secondary)
                }
            }
            TableColumn("Status", value: \.resultKey) { repo in
                if let result = repo.result {
                    // git prints hints around the real error; show the fatal/error line when there is one.
                    let lines = result.split(separator: "\n")
                    Text(lines.first { $0.hasPrefix("fatal:") || $0.hasPrefix("error:") } ?? lines.first ?? "")
                        .foregroundStyle(repo.failed ? .red : .secondary)
                        .help(result)
                }
            }
            TableColumn("Último commit", value: \.lastCommitKey) { repo in
                if let date = repo.status?.lastCommit {
                    // UI strings are hardcoded Portuguese, so dates follow suit regardless of bundle localizations.
                    let ptBR = Locale(identifier: "pt_BR")
                    Text(date, format: Date.RelativeFormatStyle(presentation: .named, locale: ptBR))
                        .foregroundStyle(.secondary)
                        .help(date.formatted(Date.FormatStyle(date: .long, time: .shortened, locale: ptBR)))
                }
            }
            .width(min: 90, ideal: 110)
        }
        .overlay { if visible.isEmpty && !query.isEmpty { ContentUnavailableView.search(text: query) } }
        .contextMenu(forSelectionType: URL.self) { urls in
            if urls.count == 1, let repo = store.repos.first(where: { $0.url == urls.first }) {
                Button("Sobre") { about = repo }
                Divider()
            }
            Button("Mostrar no Finder") { NSWorkspace.shared.activateFileViewerSelecting(Array(urls)) }
            ForEach(openers, id: \.bundleID) { opener in
                if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: opener.bundleID) {
                    Button(opener.title) {
                        NSWorkspace.shared.open(Array(urls), withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
                    }
                }
            }
            Divider()
            Button("Push") { Task { await store.run(.push, on: Array(urls)) } }
                .disabled(store.running)
            Button("Copiar path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
            }
            Divider()
            if scope == .ignored {
                Button("Deixar de ignorar") { store.setIgnored(urls, false) }
            } else {
                Button("Ignorar") { store.setIgnored(urls, true) }
            }
        } primaryAction: { urls in
            urls.forEach { NSWorkspace.shared.open($0) }
        }
    }

    /// Sidebar menu shared by "Todas" (folder nil = every folder) and each folder.
    @ViewBuilder private func batchMenu(for folder: URL?) -> some View {
        Group {
            Button("Fetch") { Task { await store.run(.fetch, in: folder) } }
            Button("Pull") { Task { await store.run(.pull, in: folder) } }
        }
        .disabled(store.running)
        Button("Copiar relatório") { store.copyReport(for: folder) }
            .help("Copia os paths dos repos com mudanças pendentes, para colar num coding agent")
    }

    /// "Open with" targets in the row context menu; an app missing from this Mac is simply not listed.
    private let openers = [
        (title: "Abrir no Terminal", bundleID: "com.apple.Terminal"),
        (title: "Abrir com Code", bundleID: "com.microsoft.VSCode"),
        (title: "Abrir com Zed", bundleID: "dev.zed.Zed"),
    ]
}

/// One repo's pending work: changed files and commits on no remote, with a button to copy it all.
struct AboutSheet: View {
    let repo: Repo
    @State private var text = "Carregando…"
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(repo.name).font(.headline)
            ScrollView {
                Text(text).monospaced().textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: {
                    Label { Text("Exportar Contexto") } icon: { Image(systemName: "doc.on.clipboard").foregroundStyle(Color.brand) }
                }
                AgentMenu { store.manage(with: $0, repo: repo.url, context: text) }
                    .help("Abre um coding agent no Terminal neste repo, com este contexto, para decidir o que fazer")
                Spacer()
                Button("OK") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(Color.brand)
            }
        }
        .padding()
        .frame(width: 600, height: 420)
        .task {
            var parts = [contextReport(repos: [(url: repo.url, status: repo.status)])]
            do {
                let d = try await Git.pendingDetails(of: repo.url)
                if !d.files.isEmpty { parts.append("Arquivos não commitados:\n\n" + d.files.joined(separator: "\n") + "\n") }
                if !d.commits.isEmpty { parts.append("Commits não enviados:\n\n" + d.commits.joined(separator: "\n") + "\n") }
            } catch {
                parts.append((error as? GitError)?.message ?? error.localizedDescription)
            }
            text = parts.joined(separator: "\n")
        }
    }
}

/// "…" menu that opens Claude or Codex in Terminal; `open` gets the agent's command name.
struct AgentMenu: View {
    let open: (String) -> Void
    var body: some View {
        Menu {
            Button("Gerenciar com o Claude") { open("claude") }
            Button("Gerenciar com o Codex") { open("codex") }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .opacity(0.5)
    }
}

import AppKit
import RepoCommonsCore
import SwiftUI

@main
struct RepoCommonsApp: App {
    @State private var store = Store()
    @AppStorage("language") private var language = Language.pt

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
            // Rebuilt on a language change, so every tr() string switches at once.
            ContentView().environment(store).environment(\.locale, appLocale).frame(minWidth: 800, minHeight: 400).id(language)
        }
        Settings { SettingsView() }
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
        panel.prompt = tr("Adicionar", "Add")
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
    @State private var sortOrder = [Self.savedComparator()]
    @AppStorage("rememberSort") private var rememberSort = true
    @AppStorage("autoRefreshMinutes") private var autoRefreshMinutes = 0
    @AppStorage("fetchOnLaunch") private var fetchOnLaunch = false

    private static func savedComparator() -> KeyPathComparator<Repo> {
        let d = UserDefaults.standard
        guard d.object(forKey: "rememberSort") == nil || d.bool(forKey: "rememberSort") else { return KeyPathComparator(\Repo.name) }
        return comparator(d.string(forKey: "sortColumn") ?? "", reverse: d.bool(forKey: "sortReverse"))
    }

    /// Table sort columns by the name saved in UserDefaults, so the chosen order survives a relaunch.
    private static let sortColumns: [(name: String, keyPath: PartialKeyPath<Repo>)] = [
        ("name", \Repo.name), ("branch", \Repo.branchKey), ("changes", \Repo.changesKey),
        ("ahead", \Repo.aheadKey), ("result", \Repo.resultKey), ("lastCommit", \Repo.lastCommitKey),
    ]

    private static func comparator(_ name: String, reverse: Bool) -> KeyPathComparator<Repo> {
        let order: SortOrder = reverse ? .reverse : .forward
        switch name {
        case "branch": return KeyPathComparator(\Repo.branchKey, order: order)
        case "changes": return KeyPathComparator(\Repo.changesKey, order: order)
        case "ahead": return KeyPathComparator(\Repo.aheadKey, order: order)
        case "result": return KeyPathComparator(\Repo.resultKey, order: order)
        case "lastCommit": return KeyPathComparator(\Repo.lastCommitKey, order: order)
        default: return KeyPathComparator(\Repo.name, order: order)
        }
    }

    private func saveSort() {
        guard rememberSort, let first = sortOrder.first,
              let name = Self.sortColumns.first(where: { $0.keyPath == first.keyPath })?.name else { return }
        UserDefaults.standard.set(name, forKey: "sortColumn")
        UserDefaults.standard.set(first.order == .reverse, forKey: "sortReverse")
    }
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
                BrandLabel(title: tr("Todas", "All"), icon: "square.stack.3d.up")
                    .tag(Scope.all)
                    .contextMenu { batchMenu(for: nil) }
                Section(tr("Pastas", "Folders")) {
                    ForEach(store.folders, id: \.self) { folder in
                        BrandLabel(title: folder.lastPathComponent, icon: "folder")
                            .help(folder.path)
                            .tag(Scope.folder(folder))
                            .contextMenu {
                                batchMenu(for: folder)
                                Divider()
                                Button(tr("Remover", "Remove")) {
                                    if scope == .folder(folder) { scope = .all }
                                    store.remove(folder)
                                }
                            }
                    }
                }
                if ignoredCount > 0 {
                    Section {
                        BrandLabel(title: tr("Ignorados", "Ignored"), icon: "eye.slash")
                            .badge(ignoredCount)
                            .tag(Scope.ignored)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button { store.copyContext() } label: {
                        Label { Text(tr("Exportar Contexto", "Export Context")) } icon: { Image(systemName: "doc.on.clipboard").foregroundStyle(Color.brand) }
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.borderless)
                    .help(tr("Copia o estado de todos os repos (exceto ignorados), para colar num coding agent", "Copies the state of every repo (except ignored), to paste into a coding agent"))
                    AgentMenu { store.manage(with: $0) }
                    .help(tr("Abre um coding agent no Terminal com o contexto, para decidir o que fazer em cada repo pendente", "Opens a coding agent in Terminal with the context, to decide what to do with each pending repo"))
                }
                .padding(10)
                .disabled(store.repos.isEmpty)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
            .onChange(of: ignoredCount) { if ignoredCount == 0, scope == .ignored { scope = .all } }
        } detail: {
            if store.folders.isEmpty {
                ContentUnavailableView {
                    Label(tr("Nenhuma pasta", "No folders"), systemImage: "folder.badge.plus")
                } description: {
                    Text(tr("Adicione pastas que contêm repositórios git.", "Add folders that contain git repositories."))
                } actions: {
                    Button(tr("Adicionar pasta…", "Add Folder…")) { store.addFolders() }
                }
            } else {
                VStack(spacing: 0) {
                    // Own row under the toolbar instead of .searchable, which squeezes into the toolbar's width.
                    HStack(spacing: 8) {
                        HStack {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField(tr("Buscar", "Search"), text: $query, prompt: Text(tr("Buscar por repo, caminho ou branch", "Search by repo, path or branch")))
                                .textFieldStyle(.plain)
                                .onExitCommand { query = "" }
                            if !query.isEmpty {
                                Button(tr("Limpar", "Clear"), systemImage: "xmark.circle.fill") { query = "" }
                                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                        Toggle(tr("Só sujos", "Only dirty"), isOn: $onlyDirty).toggleStyle(.button)
                        Toggle(tr("Só unpushed", "Only unpushed"), isOn: $onlyUnpushed).toggleStyle(.button)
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
                Button(tr("Adicionar pasta", "Add Folder"), systemImage: "folder.badge.plus") { store.addFolders() }
                Group {
                    Button(tr("Atualizar", "Refresh"), systemImage: "arrow.clockwise") { Task { await store.refresh() } }
                        .keyboardShortcut("r")
                    Button("Fetch", systemImage: "arrow.down.circle") { Task { await store.run(.fetch, in: folder) } }
                        .help(folder == nil ? tr("Fetch em todos os repos", "Fetch every repo") : tr("Fetch nos repos desta pasta", "Fetch the repos in this folder"))
                    Button("Pull", systemImage: "arrow.down.to.line") { Task { await store.run(.pull, in: folder) } }
                        .help(folder == nil ? tr("Pull (ff-only) em todos os repos", "Pull (ff-only) every repo") : tr("Pull (ff-only) nos repos desta pasta", "Pull (ff-only) the repos in this folder"))
                }
                .disabled(store.running || scope == .ignored)
                SettingsLink { Label(tr("Ajustes", "Settings"), systemImage: "gearshape") }
                    .help(tr("Ajustes", "Settings"))
            }
        }
        .task {
            await store.refresh()
            if fetchOnLaunch { await store.run(.fetch, in: nil) }
        }
        .task(id: autoRefreshMinutes) {
            // Status only, never fetch: a local, quiet rescan every N minutes while the window is open.
            guard autoRefreshMinutes > 0 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(autoRefreshMinutes * 60))
                if !Task.isCancelled { await store.refresh() }
            }
        }
        .onChange(of: sortOrder) { saveSort() }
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
                    Text((s.branch ?? "(detached)") + (noUpstream ? tr("  · sem upstream", "  · no upstream") : ""))
                        .foregroundStyle(noUpstream ? Color.orange : .primary)
                }
            }
            TableColumn(tr("Mudanças", "Changes"), value: \.changesKey) { repo in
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
            TableColumn(tr("Último commit", "Last commit"), value: \.lastCommitKey) { repo in
                if let date = repo.status?.lastCommit {
                    Text(date, format: Date.RelativeFormatStyle(presentation: .named, locale: appLocale))
                        .foregroundStyle(.secondary)
                        .help(date.formatted(Date.FormatStyle(date: .long, time: .shortened, locale: appLocale)))
                }
            }
            .width(min: 90, ideal: 110)
        }
        .overlay { if visible.isEmpty && !query.isEmpty { ContentUnavailableView.search(text: query) } }
        .contextMenu(forSelectionType: URL.self) { urls in
            if urls.count == 1, let repo = store.repos.first(where: { $0.url == urls.first }) {
                Button(tr("Sobre", "About")) { about = repo }
                Divider()
            }
            Button(tr("Mostrar no Finder", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting(Array(urls)) }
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
            Button(tr("Copiar path", "Copy Path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
            }
            Divider()
            if scope == .ignored {
                Button(tr("Deixar de ignorar", "Stop Ignoring")) { store.setIgnored(urls, false) }
            } else {
                Button(tr("Ignorar", "Ignore")) { store.setIgnored(urls, true) }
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
        Button(tr("Copiar relatório", "Copy Report")) { store.copyReport(for: folder) }
            .help(tr("Copia os paths dos repos com mudanças pendentes, para colar num coding agent", "Copies the paths of repos with pending changes, to paste into a coding agent"))
    }

    /// "Open with" targets in the row context menu; an app missing from this Mac is simply not listed.
    private let openers = [
        (title: tr("Abrir no Terminal", "Open in Terminal"), bundleID: "com.apple.Terminal"),
        (title: tr("Abrir com Code", "Open with Code"), bundleID: "com.microsoft.VSCode"),
        (title: tr("Abrir com Zed", "Open with Zed"), bundleID: "dev.zed.Zed"),
    ]
}

/// One repo's pending work: changed files and commits on no remote, with a button to copy it all.
struct AboutSheet: View {
    let repo: Repo
    @State private var details: (files: [String], commits: [String])?
    @State private var error: String?
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss

    /// Plain-text version of what the sheet shows, for the clipboard and the agent.
    private var text: String {
        var parts = [contextReport(repos: [(url: repo.url, status: repo.status)])]
        if let d = details {
            if !d.files.isEmpty { parts.append("Arquivos não commitados:\n\n" + d.files.joined(separator: "\n") + "\n") }
            if !d.commits.isEmpty { parts.append("Commits não enviados:\n\n" + d.commits.joined(separator: "\n") + "\n") }
        }
        if let error { parts.append(error) }
        return parts.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    } else if let d = details {
                        if d.files.isEmpty && d.commits.isEmpty {
                            Label(tr("Nada pendente", "Nothing pending"), systemImage: "checkmark.circle").foregroundStyle(.secondary)
                        }
                        if !d.files.isEmpty {
                            section(tr("Arquivos não commitados", "Uncommitted files"), d.files.count) {
                                ForEach(d.files, id: \.self) { FileRow(line: $0) }
                            }
                        }
                        if !d.commits.isEmpty {
                            section(tr("Commits não enviados", "Unpushed commits"), d.commits.count) {
                                ForEach(d.commits, id: \.self) { line in
                                    let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                                        Text(parts[0]).monospaced().foregroundStyle(Color.brand)
                                        Text(parts.count > 1 ? parts[1] : "").lineLimit(1).truncationMode(.tail)
                                    }
                                }
                            }
                        }
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            Divider()
            HStack {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                } label: {
                    Label { Text(tr("Exportar Contexto", "Export Context")) } icon: { Image(systemName: "doc.on.clipboard").foregroundStyle(Color.brand) }
                }
                AgentMenu { store.manage(with: $0, repo: repo.url, context: text) }
                    .help(tr("Abre um coding agent no Terminal neste repo, com este contexto, para decidir o que fazer", "Opens a coding agent in Terminal in this repo, with this context, to decide what to do"))
                Spacer()
                Button("OK") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(Color.brand)
            }
            .disabled(details == nil && error == nil)
            .padding()
        }
        .frame(width: 600, height: 460)
        .task {
            do { details = try await Git.pendingDetails(of: repo.url) } catch {
                self.error = (error as? GitError)?.message ?? error.localizedDescription
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "folder").foregroundStyle(Color.brand)
                Text(repo.name).font(.title3.bold())
                if let s = repo.status {
                    Text(s.branch ?? "detached")
                        .font(.callout.monospaced())
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
            }
            Text(repo.url.path).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            if let s = repo.status {
                HStack(spacing: 14) {
                    if s.changes > 0 { stat("pencil", tr("\(s.changes) não commitados", "\(s.changes) uncommitted"), .orange) }
                    if s.ahead > 0 { stat("arrow.up", tr("\(s.ahead) não enviados", "\(s.ahead) unpushed"), .orange) }
                    if s.behind > 0 { stat("arrow.down", tr("\(s.behind) atrás", "\(s.behind) behind"), .secondary) }
                    if s.branch != nil && !s.hasUpstream { stat("exclamationmark.circle", tr("sem upstream", "no upstream"), .orange) }
                    if !s.isPending && s.behind == 0 { stat("checkmark.circle", tr("limpo", "clean"), .secondary) }
                    Spacer()
                    if let date = s.lastCommit {
                        stat("clock", tr("último commit ", "last commit ") + date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: appLocale)), .secondary)
                            .lineLimit(1)
                    }
                }
                .font(.callout)
                .padding(.top, 4)
            }
        }
    }

    private func stat(_ icon: String, _ title: String, _ color: Color) -> some View {
        Label(title, systemImage: icon).foregroundStyle(color)
    }

    private func section(_ title: String, _ count: Int, @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(title) (\(count))").font(.headline)
            rows()
        }
    }
}

/// One `git status --short` line: a coloured kind badge, then the path with its folder dimmed.
struct FileRow: View {
    let line: String

    var body: some View {
        let code = String(line.prefix(2))
        let path = String(line.dropFirst(3))
        let (label, color) = Self.kind(code)
        let slash = path.lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex
        HStack(spacing: 10) {
            Text(label)
                .font(.caption.bold())
                .foregroundStyle(color)
                .frame(width: 84, alignment: .leading)
            (Text(path[..<slash]).foregroundStyle(.secondary) + Text(path[slash...]))
                .monospaced()
                .lineLimit(1).truncationMode(.middle)
            if code.first != " " && code.first != "?" {
                Text("staged").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private static func kind(_ code: String) -> (String, Color) {
        if code == "??" { return (tr("NOVO", "NEW"), .orange) }
        if code.contains("U") || code == "AA" || code == "DD" { return (tr("CONFLITO", "CONFLICT"), .red) }
        if code.contains("D") { return (tr("REMOVIDO", "DELETED"), .orange) }
        if code.contains("R") { return (tr("RENOMEADO", "RENAMED"), .orange) }
        if code.contains("A") { return (tr("ADICIONADO", "ADDED"), .orange) }
        return (tr("MODIFICADO", "MODIFIED"), .orange)
    }
}

/// "…" menu that opens Claude or Codex in Terminal; `open` gets the agent's command name.
struct AgentMenu: View {
    let open: (String) -> Void
    var body: some View {
        Menu {
            Button(tr("Gerenciar com o Claude", "Manage with Claude")) { open("claude") }
            Button(tr("Gerenciar com o Codex", "Manage with Codex")) { open("codex") }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .opacity(0.5)
    }
}

enum Language: String { case system, pt, en }

/// UI text in the chosen language: Portuguese (default) or English; "Sistema" follows macOS (Portuguese if it is pt).
/// Reports and agent prompts stay Portuguese.
func tr(_ pt: String, _ en: String) -> String { isPortuguese ? pt : en }

var isPortuguese: Bool {
    switch Language(rawValue: UserDefaults.standard.string(forKey: "language") ?? "") ?? .pt {
    case .pt: true
    case .en: false
    case .system: Locale.preferredLanguages.first?.hasPrefix("pt") ?? false
    }
}

var appLocale: Locale { Locale(identifier: isPortuguese ? "pt_BR" : "en_US") }

/// Ajustes (⌘,): language, table sort memory, auto refresh and fetch on launch.
struct SettingsView: View {
    @AppStorage("language") private var language = Language.pt
    @AppStorage("rememberSort") private var rememberSort = true
    @AppStorage("autoRefreshMinutes") private var autoRefreshMinutes = 0
    @AppStorage("fetchOnLaunch") private var fetchOnLaunch = false

    var body: some View {
        Form {
            Picker(tr("Idioma", "Language"), selection: $language) {
                Text(tr("Sistema", "System")).tag(Language.system)
                Text("Português").tag(Language.pt)
                Text("English").tag(Language.en)
            }
            Toggle(tr("Lembrar a ordenação da tabela", "Remember the table sort order"), isOn: $rememberSort)
            Picker(tr("Atualizar status automaticamente", "Refresh status automatically"), selection: $autoRefreshMinutes) {
                Text(tr("Nunca", "Never")).tag(0)
                ForEach([5, 15, 30], id: \.self) { Text(tr("A cada \($0) min", "Every \($0) min")).tag($0) }
            }
            Toggle(tr("Fazer fetch ao abrir o app", "Fetch when the app opens"), isOn: $fetchOnLaunch)
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize()
        .id(language)
    }
}

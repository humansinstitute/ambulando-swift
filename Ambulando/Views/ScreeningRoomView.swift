import AmbulandoCore
import AVKit
import SwiftUI

private let amber = Color(red: 1, green: 0.72, blue: 0.39)
private let panel = Color(white: 0.13)

private struct ScreeningIndex: Equatable, Sendable {
    var files: [FileRecord] = []
    var channelNames: [String: String] = [:]
}

/// Built-in File napplet. Only the host handles revisions and private media bytes.
struct ScreeningRoomView: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore

    private var allowed: Bool {
        model.isUnlocked && model.canRead && !model.navigation.value.accessLost &&
        model.selectedWorkspaceBoundary != nil && model.selectedWorkspace?.id == workspace.id &&
        model.selectedWorkspace?.appNpub == workspace.appNpub
    }

    var body: some View {
        Group {
            if allowed {
                ScreeningLibrary(workspace: workspace, store: store)
                    .id(model.selectedWorkspaceBoundary?.id)
            } else {
                ContentUnavailableView("Screening Room unavailable", systemImage: "lock",
                                       description: Text("Unlock and check your workspace access."))
            }
        }.navigationTitle("Screening Room")
    }
}

private struct ScreeningLibrary: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let store: LocalStore
    @State private var library = LiveQuery(initial: ScreeningIndex())
    @State private var selection: String?
    @State private var filter = ""

    private var files: [FileRecord] {
        library.value.files.filter { file in
            filter.isEmpty || file.displayName.localizedCaseInsensitiveContains(filter) ||
            library.value.channelNames[file.channelId]?.localizedCaseInsensitiveContains(filter) == true
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let selection, let file = library.value.files.first(where: { $0.id == selection }) {
                    HStack {
                        Button("Projects", systemImage: "chevron.left") { self.selection = nil }
                        Spacer()
                        Text(library.value.channelNames[file.channelId] ?? "Channel").lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                    ScreeningSubmission(file: file, workspace: workspace)
                        .id([file.id, file.channelId, String(file.rowVersion), file.storageObjectId ?? ""])
                } else {
                    HStack {
                        Label("Screening Room", systemImage: "film.stack")
                            .font(.title2.bold()).foregroundStyle(amber)
                        Spacer()
                        Button { refresh(force: true) } label: { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel("Refresh projects")
                    }
                    TextField("Search projects and channels", text: $filter)
                        .textFieldStyle(.roundedBorder)
                    if let error = library.error {
                        Text(error).foregroundStyle(.secondary)
                    } else if !library.loaded {
                        ProgressView("Reading saved projects…")
                    } else if files.isEmpty {
                        ContentUnavailableView(filter.isEmpty ? "No projects loaded" : "No matching projects",
                            systemImage: "film", description: Text(filter.isEmpty ?
                            "Refresh to check accessible channels. Agents submit projects as .screening.json Files." :
                            "Try another project or channel name."))
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 258), spacing: 14)], spacing: 14) {
                            ForEach(files) { file in
                                Button { selection = file.id } label: {
                                    VStack(alignment: .leading, spacing: 14) {
                                        HStack {
                                            Image(systemName: "play.rectangle.fill").font(.title).foregroundStyle(amber)
                                            Spacer()
                                            Text(ChatTime.label(file.updatedAt)).font(.caption).foregroundStyle(.secondary)
                                        }
                                        Text(String(file.displayName.dropLast(ScreeningProject.suffix.count)))
                                            .font(.headline).lineLimit(2, reservesSpace: true)
                                        Label(library.value.channelNames[file.channelId] ?? "Channel", systemImage: "number")
                                            .font(.subheadline).lineLimit(1).foregroundStyle(.secondary)
                                    }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                                        .background(panel, in: RoundedRectangle(cornerRadius: 14))
                                }.buttonStyle(.plain).accessibilityIdentifier("screening.project." + file.id)
                            }
                        }
                    }
                    Text("Saved projects appear first. Refresh checks channel file lists. Older submissions in large channels may be missing.")
                        .foregroundStyle(.secondary).font(.caption)
                }
            }.frame(maxWidth: 1150, alignment: .leading).padding(18).frame(maxWidth: .infinity)
        }
        .environment(\.colorScheme, .dark).tint(amber)
        .background(Color(white: 0.07))
        .task {
            let w = workspace.id
            library.start(store: store, matches: { $0.workspaceId == w && [.files, .channels, .access].contains($0.table) }) {
                let files = try await store.reader.screeningFiles(workspaceId: w)
                let channels = try await store.reader.channels(workspaceId: w)
                return ScreeningIndex(files: files, channelNames: Dictionary(uniqueKeysWithValues: channels.map { ($0.id, $0.name) }))
            }
            refresh(force: false)
        }
        .onDisappear { library.stop() }
    }

    private func refresh(force: Bool) {
        guard let sync = model.sync, let c = model.connection else { return }
        Task { await sync.refreshFiles(c, workspace, reuseRecent: true, priority: .background, force: force) }
    }
}

private struct ScreeningSubmission: View {
    @Environment(AppModel.self) private var model
    let file: FileRecord
    let workspace: WorkspaceRecord
    @State private var project: ScreeningProject?
    @State private var selected: String?
    @State private var failure: String?
    @State private var generation = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let project {
                HStack {
                    Text(project.title).font(.title2.bold())
                    Spacer()
                    Button("Reload", systemImage: "arrow.clockwise") { generation += 1 }
                }
                if !project.detail.isEmpty { Text(project.detail).foregroundStyle(.secondary) }
                if let film = project.films.first(where: { $0.id == selected }) {
                    ScreeningFilm(workspace: workspace, project: project, film: film)
                        .id([project.id, project.version, film.id])
                }
                Text("Films (\(project.films.count))").font(.headline)
                ForEach(project.films) { film in
                    Button { selected = film.id } label: {
                        HStack {
                            Image(systemName: film.id == selected ? "play.circle.fill" : "film")
                            Text(film.title).multilineTextAlignment(.leading)
                            Spacer()
                            if film.id == selected { Image(systemName: "checkmark") }
                        }.padding(12).foregroundStyle(film.id == selected ? amber : Color.white)
                            .background(panel, in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain).accessibilityIdentifier("screening.film." + film.id)
                }
            } else if let failure {
                Text(failure)
                Button("Retry") { generation += 1 }
            } else { ProgressView("Opening project…") }
        }
        .task(id: generation) {
            failure = nil
            project = nil
            guard let sync = model.sync, let c = model.connection else { failure = "Reconnect to open this project."; return }
            do {
                let value = try await sync.screeningProject(c, workspace, file: file)
                try Task.checkCancellation()
                if !value.films.contains(where: { $0.id == selected }) { selected = value.films.first?.id }
                project = value
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}

private struct ScreeningFilm: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let project: ScreeningProject
    let film: ScreeningProject.Film
    @State private var revisions: [ScreeningCut] = []
    @State private var current: String?
    @State private var failure: String?
    @State private var generation = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(film.title).font(.title3.bold()).foregroundStyle(amber)
            if !film.note.isEmpty { Text(film.note).font(.callout) }
            if let failure {
                Text(failure)
                Button("Retry history") { generation += 1 }
            } else if revisions.isEmpty {
                ProgressView("Checking revisions…")
            } else {
                if let cut = revisions.first(where: { $0.id == current }) {
                    ScreeningPlayer(workspace: workspace, project: project, film: film, cut: cut).id(cut.id)
                } else {
                    Text("The submitted revision is unavailable. Select another cut below.")
                }
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(revisions) { cut in
                            Button {
                                current = cut.id
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("V\(cut.number)" + (cut.id == film.submitted ? " · Submitted" : "") + (cut.latest ? " · Latest" : ""))
                                        .font(.subheadline.bold())
                                    Text(String(cut.createdAt.prefix(10)) + " · " + byteLabel(cut.size)).font(.caption)
                                }.padding(11).foregroundStyle(cut.id == current ? Color.black : Color.white)
                                    .background(cut.id == current ? amber : panel, in: RoundedRectangle(cornerRadius: 10))
                            }.buttonStyle(.plain).accessibilityIdentifier("screening.revision.\(cut.number)")
                        }
                    }.padding(.bottom, 6)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: generation) {
            failure = nil
            guard let sync = model.sync, let c = model.connection else { failure = "Reconnect to view revisions."; return }
            do {
                let cuts = try await sync.screeningCuts(c, workspace, project: project, film: film)
                try Task.checkCancellation()
                current = film.submitted
                revisions = cuts
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}

private struct ScreeningPlayer: View {
    @Environment(AppModel.self) private var model
    let workspace: WorkspaceRecord
    let project: ScreeningProject
    let film: ScreeningProject.Film
    let cut: ScreeningCut
    @State private var loader: MediaLoader?
    @State private var failure: String?
    @State private var generation = 0

    var body: some View {
        ZStack {
            Color.black
            if let failure {
                VStack {
                    Text(failure).multilineTextAlignment(.center)
                    Button("Retry playback") { generation += 1 }
                }.padding()
            } else if let loader {
                HostVideoView(player: loader.player)
                    .onReceive(loader.player.publisher(for: \.status)) { status in
                        if status == .failed { fail("This revision could not be played on this device.") }
                    }
            } else { ProgressView("Loading original · " + byteLabel(cut.size)) }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .frame(maxWidth: 880)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .task(id: generation) {
            failure = nil
            guard let sync = model.sync, let c = model.connection else { fail("Reconnect to open this revision."); return }
            do {
                let media = try await sync.screeningMedia(c, workspace, project: project, film: film, cut: cut)
                try Task.checkCancellation()
                loader = MediaLoader(resource: media, type: cut.type)
            } catch { if !Task.isCancelled { fail(error.localizedDescription) } }
        }
        .onDisappear { loader?.stop(); loader = nil }
    }

    private func fail(_ text: String) {
        loader?.stop()
        loader = nil
        failure = text
    }
}

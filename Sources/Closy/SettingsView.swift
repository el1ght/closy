import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?

    func show(state: AppState) {
        state.profiles.reload() // profile folders copied in by hand (see README) show up
        Task { await state.refreshLogin() } // e.g. right after `claude auth login` in Terminal
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "Closy"
            w.isReleasedWhenClosed = false
            w.appearance = NSAppearance(named: .darkAqua)
            w.minSize = NSSize(width: 760, height: 560)
            w.contentView = NSHostingView(rootView: SettingsView().environmentObject(state))
            w.center()
            Stealth.protect(w, overlay: false) // invisible in a share too, if opened mid-call
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        Stealth.applyExcludeShape(window!)
    }
}

struct SettingsView: View {
    @EnvironmentObject var state: AppState
    /// The open tab. Without an explicit selection the TabView jumped back to the first tab on every
    /// AppState update (a transcript line, a status), so the other tabs could not be used during a
    /// call (reproduced 05.11.2026).
    @State private var tab = Tab.profile
    enum Tab: Hashable { case profile, assistant, stealth }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The hints overlay has no Dock icon or menu: this is the visible way to bring it back.
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Островок Closy")).font(.system(size: 13, weight: .semibold))
                    Text(L("⌥⌘\\ показывает и прячет его из любого приложения (\\ — клавиша над Return, раскладка не важна). ⌥⌘, открывает эти настройки."))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Picker(L("Язык интерфейса"), selection: $state.settings.uiLanguage) {
                    ForEach(UILanguage.allCases) { Text($0.name).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Button(state.overlayVisible ? L("Скрыть островок") : L("Показать островок")) { state.overlayVisible.toggle() }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
            ShareVisibilityRow()
            TabView(selection: $tab) {
                ProfileTab().tabItem { Text(L("Профиль")) }.tag(Tab.profile)
                AssistantTab().tabItem { Text(L("Ассистент")) }.tag(Tab.assistant)
                StealthTab().tabItem { Text(L("Скрытность")) }.tag(Tab.stealth)
            }
        }
        .padding(14)
        .frame(minWidth: 740, minHeight: 540)
        .environment(\.colorScheme, .dark)
    }
}

/// The same switch as the eye on the overlay, spelled out: what the others in the call see now.
private struct ShareVisibilityRow: View {
    @EnvironmentObject var state: AppState
    /// Showing Closy takes a second click within a few seconds, like ⌥-click on the overlay eye.
    @State private var armed = false

    var body: some View {
        let on = state.visibleInShare
        HStack(spacing: 12) {
            Image(systemName: on ? "eye.fill" : "eye.slash.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(on ? Color.red : Color.green)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(on ? L("Closy ВИДНО на демонстрации экрана") : L("Closy скрыт от демонстрации экрана"))
                    .font(.system(size: 13, weight: .semibold))
                Text(on
                     ? L("Собеседники видят островок и это окно, как любое другое. Пока так, вокруг островка красная рамка.")
                     : L("В Zoom, Google Meet и Teams островок и это окно в демонстрацию не попадают, у тебя на экране всё как обычно. При каждом запуске Closy снова скрыт, а если демонстрация начнётся, пока он виден, он скроется сам."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(on ? L("Скрыть от демонстрации") : armed ? L("Нажми ещё раз: Closy увидят все") : L("Показать на демонстрации")) {
                if on { state.setVisibleInShare(false) }
                else if armed { armed = false; state.setVisibleInShare(true) }
                else {
                    armed = true
                    Task { try? await Task.sleep(nanoseconds: 4_000_000_000); armed = false }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color.red.opacity(0.16) : Color.green.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(on ? Color.red.opacity(0.75) : Color.green.opacity(0.25), lineWidth: 1))
    }
}

// MARK: - Profile

private struct ProfileTab: View {
    @EnvironmentObject var state: AppState
    @State private var field: ProfileField = .resume
    /// The fifth segment: the profile's folders and files (not a text field).
    @State private var showFolders = false
    @State private var text = ""
    @State private var name = ""
    @State private var role = ""
    @State private var loadedFor: String?
    @State private var saveTask: Task<Void, Never>?
    @State private var importError: String?

    private var profileID: String? { state.activeProfile?.id }
    private var kind: ProfileKind { state.activeProfile?.kind ?? .interview }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Picker(L("Профиль"), selection: Binding(get: { state.activeProfile?.id ?? "" },
                                                     set: { state.settings.activeProfileID = $0 })) {
                    ForEach(state.profiles.profiles) { p in Text(p.name).tag(p.id) }
                }
                .frame(maxWidth: 320)
                Button(L("Новый")) { let p = state.profiles.create(name: L("Новая компания")); state.settings.activeProfileID = p.id }
                Button(L("Дублировать")) {
                    guard let id = profileID else { return }
                    let p = state.profiles.create(name: (state.activeProfile?.name ?? "") + L(" (копия)"), copying: id)
                    state.settings.activeProfileID = p.id
                }.disabled(profileID == nil)
                Button(L("В Finder")) { if let id = profileID { NSWorkspace.shared.open(state.profiles.folder(id)) } }.disabled(profileID == nil)
                Spacer()
                Button(L("Удалить"), role: .destructive) {
                    guard let id = profileID else { return }
                    state.profiles.delete(id)
                    state.settings.activeProfileID = state.profiles.profiles.first?.id
                }.disabled(profileID == nil)
            }

            if let id = profileID {
                HStack(spacing: 10) {
                    // Each kind has its own prompt: a lab defense never gets the job-interview one.
                    Picker("", selection: Binding(get: { kind }, set: { setKind(id, $0) })) {
                        ForEach(ProfileKind.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    TextField(kind == .defense ? L("Название (работа)") : L("Название (компания)"), text: $name).onSubmit { saveMeta(id) }
                    TextField(kind == .defense ? L("Предмет (например, Моделирование ИС)") : L("Позиция (например, Senior Go Developer)"), text: $role)
                        .onSubmit { saveMeta(id) }
                }
                .textFieldStyle(.roundedBorder)
                .onChange(of: name) { _, _ in saveMeta(id) }
                .onChange(of: role) { _, _ in saveMeta(id) }

                let language = state.settings.answerLanguage(for: state.activeProfile)
                HStack(spacing: 10) {
                    Picker(L("Язык ответа"), selection: Binding(get: { language }, set: { setLanguage(id, $0) })) {
                        Text(L("Как в вопросе")).tag("auto"); Text("Українська").tag("uk"); Text("English").tag("en"); Text("Русский").tag("ru")
                    }
                    .fixedSize()
                    Text(language == "auto"
                         ? L("На языке, на котором распознан вопрос: годится, когда говорите на двух языках.")
                         : L("Только на нём, даже если вопрос распознался на другом языке."))
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                }

                Picker("", selection: Binding(get: { showFolders ? "folders" : field.rawValue }, set: { value in
                    if value == "folders" { showFolders = true } else if let f = ProfileField(rawValue: value) { showFolders = false; field = f }
                })) {
                    ForEach(ProfileField.allCases) { f in Text(f.title(kind)).tag(f.rawValue) }
                    Text(L("Папки")).tag("folders")
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if showFolders {
                    FoldersPane(profiles: state.profiles, knowledge: state.knowledge, profileID: id)
                } else {
                HStack(alignment: .top) {
                    Text(field.hint(kind)).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Text(L("%@ симв.", "\(text.count)")).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                    Button(L("Импорт файла…")) { importFile(id) }
                }

                TextEditor(text: $text)
                    .font(.system(size: 12.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
                    .onChange(of: text) { _, new in scheduleSave(new, id, field) }

                if let importError { Text(importError).font(.system(size: 11)).foregroundStyle(.orange) }
                Text(L("Изменения сохраняются сами и попадают в промпт со следующего вопроса. Смена профиля начинает новое собеседование."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            } else {
                Spacer()
                Text(L("Нет профилей. Создай профиль под компанию, вставь резюме, которое туда отправлял, и легенду опыта."))
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .id(state.settings.uiLanguage)
        .onAppear { load() }
        .onChange(of: profileID) { _, _ in load() }
        .onChange(of: field) { old, _ in
            if let id = profileID { flush(id, old) }
            load(fieldOnly: true)
        }
        .onChange(of: showFolders) { _, on in
            if on, let id = profileID { flush(id, field) }
        }
    }

    private func load(fieldOnly: Bool = false) {
        guard let p = state.activeProfile else { text = ""; return }
        if !fieldOnly || loadedFor != p.id { name = p.name; role = p.role }
        loadedFor = p.id
        text = state.profiles.read(p.id, field)
    }

    private func saveMeta(_ id: String) {
        guard var p = state.profiles.profile(id), p.name != name || p.role != role else { return }
        p.name = name.trimmed.isEmpty ? p.name : name
        p.role = role
        state.profiles.saveMeta(p)
        state.refreshPrompt()
    }

    /// A new kind is a new role, so it starts over like a profile switch: the answers given in the
    /// old role must not reach the new one through the sidecar's history recap.
    private func setKind(_ id: String, _ kind: ProfileKind) {
        guard var p = state.profiles.profile(id), p.kind != kind else { return }
        p.kind = kind
        state.profiles.saveMeta(p)
        state.newInterview() // rebuilds the prompt too
    }

    /// Applies from the next answer; the conversation goes on.
    private func setLanguage(_ id: String, _ language: String) {
        guard var p = state.profiles.profile(id), p.answerLanguage != language else { return }
        p.answerLanguage = language
        state.profiles.saveMeta(p)
        state.refreshPrompt()
    }

    private func scheduleSave(_ value: String, _ id: String, _ f: ProfileField) {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            state.profiles.write(value, id, f)
            state.refreshPrompt()
        }
    }

    private func flush(_ id: String, _ f: ProfileField) {
        saveTask?.cancel()
        state.profiles.write(text, id, f)
        state.refreshPrompt()
    }

    private func importFile(_ id: String) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = DocumentText.allowedExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let imported = try DocumentText.extract(url)
            text = text.trimmed.isEmpty ? imported : text + "\n\n" + imported
            flush(id, field)
            importError = nil
        } catch {
            importError = error.localizedDescription
        }
    }
}

/// Profile → Папки: whole folders (and single files) of the candidate's own material, too much for
/// the text fields. Closy reads the text out of them itself (see `KnowledgeStore`).
private struct FoldersPane: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var profiles: ProfileStore
    @ObservedObject var knowledge: KnowledgeStore
    let profileID: String

    private var entries: [String] { profiles.profile(profileID)?.folders ?? [] }
    private var snapshot: KnowledgeSnapshot? { knowledge.snapshot.flatMap { $0.key.profile == profileID ? $0 : nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Text(L("Целые папки или отдельные файлы с твоими материалами: заметки, истории, доки проектов, подготовка к собеседованиям. Closy сам достаёт текст из md, txt, pdf, docx, html и кода и замечает изменения. В сами папки он ничего не пишет."))
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(L("Добавить папку или файл…")) { add() }
            }

            if entries.isEmpty {
                Spacer()
                Text(L("Пока ничего не добавлено.")).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element) { i, path in
                            row(i, path)
                            if i < entries.count - 1 { Divider() }
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
            }

            HStack(spacing: 10) {
                Picker(L("Сразу в промпте"), selection: $state.settings.knowledgeChars) {
                    Text(L("ничего")).tag(0)
                    ForEach([50_000, 100_000, 200_000, 400_000], id: \.self) { Text(L("%@ тыс. симв.", "\($0 / 1000)")).tag($0) }
                }
                .frame(maxWidth: 320)
                if knowledge.scanning { ProgressView().controlSize(.small) }
                Spacer()
                Button(L("Текстовая копия")) { if let root = snapshot?.root { NSWorkspace.shared.open(root) } }
                    .disabled(snapshot?.files.isEmpty ?? true)
            }
            Text(summary).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ i: Int, _ path: String) -> some View {
        let info = snapshot?.folders.first { $0.path == path }
        return HStack(spacing: 8) {
            Image(systemName: info?.isFile == true ? "doc.text" : "folder").foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                Text(stats(info)).font(.system(size: 11)).foregroundStyle(info?.found == false ? Color.orange : Color.secondary)
            }
            Spacer()
            Group {
                Button { move(i, by: -1) } label: { Image(systemName: "arrow.up") }.disabled(i == 0).help(L("Выше: раньше попадает в промпт"))
                Button { move(i, by: 1) } label: { Image(systemName: "arrow.down") }.disabled(i == entries.count - 1)
                Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } label: { Image(systemName: "magnifyingglass") }
                    .help(L("Показать в Finder"))
                Button { remove(i) } label: { Image(systemName: "xmark") }.help(L("Убрать из профиля (сами файлы не трогаются)"))
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
    }

    private func stats(_ f: KnowledgeFolder?) -> String {
        guard let f else { return L("читаю…") }
        if !f.found { return L("не найдено: папку переместили или удалили?") }
        if f.alreadyIncluded { return L("уже входит в папку выше") }
        var s = L("файлов с текстом: %@, %@ тыс. симв., в промпте: %@", "\(f.files)", "\(f.chars / 1000)", "\(f.inPrompt)")
        if f.duplicates > 0 { s += L(", копий пропущено: %@", "\(f.duplicates)") }
        let skipped = f.unsupported + f.noText + f.tooBig + f.failed
        if skipped > 0 { s += L(", без текста или другого формата: %@", "\(skipped)") }
        if f.capped { s += L(", прочитаны первые %@ файлов", "\(KnowledgeScanner.maxFiles)") }
        return s
    }

    private var summary: String {
        let order = L("Что выше в списке, попадает в промпт первым; в папке сначала заметки (md, txt, docx), потом PDF и HTML, самые свежие вперёд, копии одного текста пропускаются.")
        guard let s = snapshot, !entries.isEmpty else { return order }
        let rest = s.rest.count
        let head = L("В промпте файлов: %@, %@ тыс. симв.", "\(s.inPrompt.count)", "\(s.inPromptChars / 1000)")
        let tail = rest == 0
            ? L("Поместилось всё.")
            : L("Остальные (%@) модель для скриншотов и «!вопроса» ищет сама; быстрые устные ответы видят только то, что в промпте.", "\(rest)")
        return [head, tail, order, L("Больше в промпте: точнее быстрые ответы, но первый ответ после изменений дольше, а лимит подписки уходит быстрее.")].joined(separator: " ")
    }

    private func save(_ list: [String]) {
        profiles.setFolders(list, for: profileID)
        state.refreshPrompt()
    }

    private func add() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = L("Добавить")
        guard panel.runModal() == .OK else { return }
        var list = entries
        for url in panel.urls where !list.contains(url.path) { list.append(url.path) }
        save(list)
    }

    private func move(_ i: Int, by step: Int) {
        var list = entries
        let j = i + step
        guard list.indices.contains(i), list.indices.contains(j) else { return }
        list.swapAt(i, j)
        save(list)
    }

    private func remove(_ i: Int) {
        var list = entries
        guard list.indices.contains(i) else { return }
        list.remove(at: i)
        save(list)
    }
}

// MARK: - Assistant

private struct AssistantTab: View {
    @EnvironmentObject var state: AppState
    private let models = ["haiku", "sonnet", "opus", "fable"]
    private let efforts = ["low", "medium", "high"]
    @State private var testShot: ScreenShot?
    @State private var testError: String?
    @State private var testing = false
    @State private var hasScreenAccess = ScreenGrab.hasAccess

    var body: some View {
        Form {
            Section(L("Доступ к Claude")) {
                LabeledContent("Claude Code") {
                    Text(ToolPaths.claude.map { $0.replacingOccurrences(of: NSHomeDirectory(), with: "~") } ?? L("не найден"))
                        .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                }
                if state.auth.kind == .apiKey {
                    LabeledContent(L("Вход")) { Text(state.auth.title) }
                    if let source = state.auth.source {
                        LabeledContent(L("Откуда")) { Text(source).textSelection(.enabled) }
                    }
                    if let masked = state.auth.masked {
                        LabeledContent(L("Значение")) { Text(masked).font(.system(size: 12, design: .monospaced)) }
                    }
                } else {
                    LabeledContent(L("Вход")) {
                        HStack(spacing: 6) {
                            if let login = state.login {
                                Image(systemName: login.loggedIn ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(login.loggedIn ? .green : .orange)
                                Text(login.summary)
                            } else {
                                Text(L("проверяю…")).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if state.auth.kind == .claudeLogin, let login = state.login, !login.loggedIn {
                    Text(login.installed
                         ? L("Запусти ./install.sh ещё раз: он откроет вход в Claude в браузере. Потом нажми «Проверить».")
                         : L("Запусти ./install.sh ещё раз: он поставит Claude Code и откроет вход. Потом нажми «Проверить»."))
                        .font(.system(size: 12)).foregroundStyle(.orange)
                }
                HStack {
                    Button(L("Проверить")) { state.reloadCredentials() }
                    Spacer()
                    Button(L("API-ключ вместо входа…")) { ClaudeAuth.openEnvFile() }.buttonStyle(.link)
                }
                Text(L("Closy работает через твой Claude Code и его вход (подписка Pro или Max, или аккаунт Console). Вход делает ./install.sh в браузере через Anthropic, Closy не видит и не хранит ни пароль, ни токены. Вместо входа можно указать ключ Claude Console: %@ в .env (%@).", ClaudeAuth.apiKeyKey, ClaudeAuth.envFiles.map { $0.path.replacingOccurrences(of: NSHomeDirectory(), with: "~") }.joined(separator: L(" или "))))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                if let usage = state.usage {
                    ForEach(usage.sorted, id: \.key) { w in
                        LabeledContent(L("Лимит: %@", w.title)) {
                            Text("\(w.percent)%" + (w.resetText.map { L(" · сброс %@", $0) } ?? ""))
                                .font(.system(size: 12).monospacedDigit())
                                .foregroundStyle(w.used >= 0.8 ? .orange : .primary)
                        }
                    }
                }
                Text(state.usage == nil
                     ? L("Лимиты подписки появятся после первого ответа: Claude присылает их вместе с ответом. С API-ключом их нет.")
                     : L("Лимиты подписки приходят вместе с ответами Claude и обновляются, когда меняются. В капсуле оверлея показано окно, которое ближе к концу."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Section(L("Модели Claude")) {
                HStack {
                    Picker(L("Быстрые ответы"), selection: $state.settings.fastModel) { ForEach(models, id: \.self) { Text($0) } }
                    Picker("effort", selection: $state.settings.fastEffort) { ForEach(efforts, id: \.self) { Text($0) } }.frame(width: 160)
                }
                HStack {
                    Picker(L("Скриншоты и «!вопрос»"), selection: $state.settings.deepModel) { ForEach(models, id: \.self) { Text($0) } }
                    Picker("effort", selection: $state.settings.deepEffort) { ForEach(efforts, id: \.self) { Text($0) } }.frame(width: 160)
                }
                Text(L("Замер 04.11.2026, реальный промпт. Устный вопрос: haiku low и high одинаково, первый токен 0,7–1,1 с, ответ ~3 с (haiku на речи не рассуждает); sonnet low 0,6–2,4 с, ответ 4–6 с. Задача со скриншотом: sonnet low 0,7–0,9 с; haiku low 0,6–3,3 с, high 2,5–5,6 с."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Section(L("Режим и экран (live coding, system design)")) {
                Picker(L("Режим собеседования (⌥⌘M)"), selection: Binding(get: { state.interviewMode }, set: { state.setMode($0) })) {
                    ForEach(Prompt.InterviewMode.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented)
                Toggle(L("Умный: устные ответы тоже на %@ (скриншоты идут туда всегда)", state.settings.deepModel), isOn: $state.settings.smart)
                Toggle(L("Код по шагам: сначала подход и первые строки, следующий кусок по ⌥⌘↩, после того, что уже набрано"), isOn: $state.settings.codeInSteps)
                Picker(L("Что снимать"), selection: $state.settings.captureArea) {
                    Text(L("Экран под курсором")).tag("display")
                    Text(L("Активное окно (код крупнее)")).tag("window")
                }.pickerStyle(.segmented)
                Text(L("В режиме «Экран» скриншот идёт с ⌥⌘↩ и вопросами текстом, а автоответ добавляет его, когда экран заметно изменился. Все запросы в этом режиме разбирает deep-модель: она уже видела экран, а на задачах с кодом sonnet/low начинал отвечать за 0,7–0,9 с (haiku сначала думал до 3,3–5,6 с). Код или system design, модель понимает сама. Свои окна Closy в кадр не попадают."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                HStack {
                    Text(hasScreenAccess ? L("Доступ «Запись экрана»: есть") : L("Доступа «Запись экрана» нет"))
                        .foregroundStyle(hasScreenAccess ? Color.secondary : Color.orange)
                    Spacer()
                    if !hasScreenAccess {
                        // A stale grant (an older build's signature) stays "on" in the list but does
                        // not apply: forget it and ask again. Then restart, macOS needs that.
                        Button(L("Запросить доступ заново")) { ScreenGrab.requestAgain() }
                        Button(L("Перезапустить Closy")) { AppRelaunch.now() }
                    }
                    Button(L("Открыть настройки доступа")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Button(testing ? L("Снимаю…") : L("Проверить снимок")) {
                        testing = true
                        let area = state.settings.captureArea
                        Task {
                            do { testShot = try await ScreenGrab.capture(area: area); testError = nil } catch { testError = error.localizedDescription }
                            hasScreenAccess = ScreenGrab.hasAccess
                            testing = false
                        }
                    }.disabled(testing)
                }
                if !hasScreenAccess {
                    Text(L("Closy включён в списке, а здесь «нет»? Нажми «Запросить доступ заново»: старое разрешение (от прошлой подписи) забудется, и macOS спросит снова. Разреши, потом «Перезапустить Closy»: доступ доходит до приложения только после перезапуска."))
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let testError { Text(testError).font(.system(size: 11)).foregroundStyle(.orange) }
                if let shot = testShot {
                    HStack(alignment: .top, spacing: 10) {
                        Image(nsImage: shot.thumb).resizable().aspectRatio(contentMode: .fit).frame(height: 90)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        Text(L("Так модель видит экран: %@×%@, %@ КБ. macOS раз в месяц переспрашивает разрешение на запись экрана: сделай этот снимок перед собеседованием, чтобы окно не всплыло во время показа экрана.", "\(Int(shot.pixelSize.width))", "\(Int(shot.pixelSize.height))", "\(shot.jpeg.count / 1024)"))
                            .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Section(L("Ответы")) {
                Toggle(L("Автоответ на вопросы интервьюера"), isOn: $state.settings.autoAnswer)
                Picker(L("Длина"), selection: $state.settings.answerLength) {
                    Text(L("Кратко")).tag("short"); Text(L("Нормально")).tag("normal"); Text(L("Подробно")).tag("long")
                }.pickerStyle(.segmented)
                Text(L("Язык ответа выбирается в профиле: Настройки → Профиль."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Section(L("Распознавание речи (локально)")) {
                Picker(L("Движок"), selection: $state.settings.sttEngine) {
                    Text(L("Phonon-2.5: ~0,1 с на фразу")).tag("phonon")
                    Text(L("Whisper large-v3 turbo: ~1 с")).tag("whisper")
                }.pickerStyle(.segmented)
                Text(state.settings.sttEngine == "phonon"
                     ? L("Phonon-2.5 (Parakeet TDT v3, 156 МБ, MLX на GPU): на M2 Pro 60–90 мс на фразу, украинский FLEURS WER 7,9%. Язык определяет сам. Нужен Python 3.10–3.13; окружение (~1,3 ГБ) ставится само при первом запуске.")
                     : L("Whisper large-v3 turbo (WhisperKit, Neural Engine): 0,9–1,8 с на фразу, язык выбирается из списка ниже, подсказки терминов из резюме."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                if !state.activeEngine.isEmpty && state.activeEngine != state.settings.sttEngine {
                    Text(L("Сейчас работает %@: выбранный движок не запустился, причина в строке ошибки на оверлее.", state.activeEngine))
                        .font(.system(size: 11)).foregroundStyle(.orange)
                }
                Picker(L("Языки собеседования"), selection: $state.settings.sttLanguages) {
                    Text("uk + en").tag("uk+en"); Text("uk").tag("uk"); Text("en").tag("en"); Text("ru + en").tag("ru+en"); Text(L("любой")).tag("auto")
                }.pickerStyle(.segmented)
                if state.settings.sttEngine == "whisper" {
                    Picker(L("Модель Whisper"), selection: $state.settings.sttModel) {
                        ForEach(Transcriber.models, id: \.id) { Text($0.title).tag($0.id) }
                    }
                } else {
                    HStack {
                        Text(PhononEngine.isInstalled ? L("Окружение Phonon установлено") : L("Окружение Phonon ещё не установлено"))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        Button(L("Переустановить Phonon")) { state.reinstallPhonon() }
                    }
                }
                HStack {
                    Text(L("Конец фразы: пауза %@ мс", "\(state.settings.endpointMs)"))
                    Slider(value: Binding(get: { Double(state.settings.endpointMs) }, set: { state.settings.endpointMs = Int($0) }), in: 400...1500, step: 50)
                }
                HStack {
                    Text(L("Пауза перед ответом %@ мс", "\(state.settings.pauseMs)"))
                    Slider(value: Binding(get: { Double(state.settings.pauseMs) }, set: { state.settings.pauseMs = Int($0) }), in: 300...2500, step: 100)
                }
                Text(L("Ожидание подстраивается под конец фразы: после «?» вдвое короче, после запятой или оборванного «and / for / що / для» не меньше 2 с, после короткого куска дольше. Если интервьюер продолжает после паузы, куски склеиваются в один вопрос, он заново распознаётся целиком, и ответ обновляется."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Toggle(L("Звук звонка (интервьюер): системный звук через Core Audio tap"), isOn: $state.settings.captureSystem)
                Toggle(L("Мой микрофон (только в наушниках, иначе дублирует интервьюера)"), isOn: $state.settings.captureMic)
                if let p = state.sttProgress { ProgressView(value: p) { Text(state.sttStatus).font(.system(size: 11)) } }
            }
            Section(L("Вид")) {
                Toggle(L("Матовое стекло (blur за окном; выключи, если нужна минимальная нагрузка на GPU)"), isOn: $state.settings.glass)
                Toggle(L("Оверлей пропускает клики (только горячие клавиши, кнопки не нажимаются)"), isOn: $state.settings.clickThrough)
                Text(L("Кнопки нажимаются, не забирая фокус у браузера. Но пока курсор над оверлеем, страница под ним видит, что мышь ушла с неё; горячие клавиши мышь не двигают."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                HStack { Text(L("Плотность фона")); Slider(value: $state.settings.opacity, in: 0.2...1) }
                HStack { Text(L("Шрифт %@", "\(Int(state.settings.fontSize))")); Slider(value: $state.settings.fontSize, in: 11...20, step: 1) }
                HStack { Text(L("Ширина %@", "\(Int(state.settings.overlayWidth))")); Slider(value: $state.settings.overlayWidth, in: 360...1000, step: 20) }
                HStack { Text(L("Высота %@", "\(Int(state.settings.overlayHeight))")); Slider(value: $state.settings.overlayHeight, in: 200...1000, step: 20) }
            }
            Section(L("Сессия")) {
                HStack {
                    Button(L("Новое собеседование (очистить контекст)")) { state.newInterview() }
                    Button(L("Логи собеседований")) { NSWorkspace.shared.open(AppPaths.sessions) }
                    Spacer()
                    Button(L("Выйти из Closy")) { NSApp.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
        .id(state.settings.uiLanguage) // rows of a Form keep their old text otherwise
        // Back from System Settings: show the permission as it is now, not as it was when this opened.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasScreenAccess = ScreenGrab.hasAccess
        }
    }
}

// MARK: - Stealth

private struct StealthTab: View {
    @EnvironmentObject var state: AppState
    @State private var running = false
    @State private var result: Stealth.TestResult?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox(L("Как прятать окна от захвата")) {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("", selection: $state.settings.stealthMode) {
                            // Showing Closy in a share is the eye (top of this window, and on the overlay).
                            ForEach(Stealth.Mode.allCases.filter { $0 != .off }) { Text($0.title).tag($0.rawValue) }
                        }
                        .pickerStyle(.radioGroup)
                        .labelsHidden()
                        Text(L("Меняется сразу, без перезапуска. Замер на macOS 15.5: Meet в Chrome, новые Zoom и Teams снимают экран через ScreenCaptureKit, и sharingType = none убирает там окно полностью, а у тебя на экране оно выглядит как обычно. Форма исключения во время любой демонстрации красит окно серым прямо у тебя на экране, поэтому по умолчанию её нет. Минус: приложения со старым способом захвата окно видят. Надёжнее всего показывать одно окно, а не весь экран."))
                            .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
                GroupBox(L("Самопроверка")) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("Показывает два тестовых квадрата, защищённый и обычный, и снимает экран так же, как это делают Zoom, Google Meet (Chrome) и Teams: через ScreenCaptureKit (скриншот и видеопоток) и отдельным процессом screencapture. Нужен доступ «Запись экрана»."))
                            .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button(running ? L("Проверяю…") : L("Запустить самопроверку")) {
                                running = true
                                Task { result = await Stealth.selfTest(); running = false }
                            }.disabled(running)
                            if let r = result {
                                Text(r.ok ? L("Всё скрыто") : L("Есть проблемы")).foregroundStyle(r.ok ? .green : .orange).font(.system(size: 12, weight: .semibold))
                            }
                        }
                        if let r = result {
                            ForEach(r.lines, id: \.self) { Text($0).font(.system(size: 12, design: .monospaced)) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
                GroupBox(L("Что уже сделано")) {
                    VStack(alignment: .leading, spacing: 5) {
                        bullet(L("Окна исключены из захвата способом, выбранным выше: sharingType = none (в ScreenCaptureKit окна нет) и/или CGSSetWindowCaptureExcludeShape (серый прямоугольник на месте окна)."))
                        bullet(L("Оверлей не берёт фокус: браузер не получает blur и «ушёл со вкладки», клики проходят сквозь окно."))
                        bullet(L("Курсор над оверлеем не меняет форму, поэтому в трансляции не видно, что под ним что-то есть."))
                        bullet(L("Нет иконки в Dock и меню-баре, нет в ⌘Tab и Mission Control."))
                        bullet(L("Горячие клавиши перехватываются системой и не доходят до браузера и Zoom."))
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
                GroupBox(L("Советы на собеседование")) {
                    VStack(alignment: .leading, spacing: 5) {
                        bullet(L("Перед звонком запусти самопроверку и сделай тестовую демонстрацию в Zoom/Meet с записью."))
                        bullet(L("Если можно, показывай окно, а не весь экран: при показе окна оверлей не попадёт в кадр ни при каком API."))
                        bullet(L("Держи оверлей у верхнего края, ближе к камере: так взгляд при чтении меньше уходит в сторону."))
                        bullet(L("Индикаторы записи в меню-баре (оранжевый микрофон, фиолетовая запись экрана) Zoom/Meet и так показывают во время звонка."))
                        bullet(L("Прокторинг-софт на компьютере (не просто демонстрация экрана) видит процессы. От него оверлей не прячется."))
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
                GroupBox(L("Горячие клавиши")) {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                        ForEach(KeyMap.rows, id: \.0) { row in
                            GridRow {
                                Text(row.0).font(.system(size: 12, design: .monospaced))
                                Text(row.1).font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
                GroupBox(L("Окружение")) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("node: " + (ToolPaths.node ?? L("не найден"))).font(.system(size: 11, design: .monospaced))
                        Text("claude: " + (ToolPaths.claude ?? L("не найден"))).font(.system(size: 11, design: .monospaced))
                        Text(L("данные: %@", AppPaths.support.path)).font(.system(size: 11, design: .monospaced))
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
                }
            }
            .padding(.vertical, 6)
        }
        .id(state.settings.uiLanguage)
    }

    private func bullet(_ s: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("•").foregroundStyle(.secondary)
            Text(s).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

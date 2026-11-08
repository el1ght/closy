import AppKit
import Carbon.HIToolbox

/// Global hotkeys through Carbon `RegisterEventHotKey`: no Accessibility permission, works while
/// other apps are focused, and the keystroke is consumed, so the browser / meeting app never
/// sees it (no key events, no focus change, nothing for a proctoring page to log).
@MainActor
final class Hotkeys {
    static let shared = Hotkeys()

    struct Combo: Hashable {
        let key: UInt32
        let mods: UInt32
    }

    private var handlers: [UInt32: () -> Void] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var groups: [String: [UInt32]] = [:]
    private var nextID: UInt32 = 1
    private var installed = false

    static let cmd = UInt32(cmdKey), opt = UInt32(optionKey), ctrl = UInt32(controlKey), shift = UInt32(shiftKey)

    func register(_ group: String, _ key: Int, _ mods: UInt32, _ handler: @escaping () -> Void) {
        install()
        let id = nextID
        nextID += 1
        var ref: EventHotKeyRef?
        let hk = EventHotKeyID(signature: OSType(0x434C_5359), id: id) // 'CLSY'
        let status = RegisterEventHotKey(UInt32(key), mods, hk, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            NSLog("Closy: hotkey \(key)/\(mods) not registered (\(status)), probably taken by another app")
            return
        }
        refs[id] = ref
        handlers[id] = handler
        groups[group, default: []].append(id)
    }

    func unregister(group: String) {
        for id in groups.removeValue(forKey: group) ?? [] {
            if let r = refs.removeValue(forKey: id) { UnregisterEventHotKey(r) }
            handlers[id] = nil
        }
    }

    func isRegistered(group: String) -> Bool { !(groups[group] ?? []).isEmpty }

    fileprivate func fire(_ id: UInt32) { handlers[id]?() }

    private func install() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hk = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard status == noErr else { return status }
            let id = hk.id
            DispatchQueue.main.async { MainActor.assumeIsolated { Hotkeys.shared.fire(id) } }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

/// The key map, shown in Settings and on the overlay. Everything sits on ⌥⌘ so it does not
/// collide with ⌘↩ (run code in CoderPad and co.), ⌘⇧ arrows (text selection) or ⌘\.
enum KeyMap {
    static var rows: [(String, String)] { [
        ("⌥⌘\\", L("показать / скрыть островок")),
        ("⌥⌘↩", L("что сказать сейчас (по разговору; в режиме «Экран» ещё и по экрану)")),
        ("⌥⌘⇧↩", L("один умный ответ: то же на deep-модели")),
        ("⌥⌘A", L("добавить скриншот в очередь (задача на несколько экранов): уйдут со следующей подсказкой")),
        ("⌥⌘2", L("факт-чек: кто ошибся в последних репликах и как поправиться")),
        ("⌥⌘M", L("режим: авто ↔ экран (в «Экране» скриншот идёт с каждой подсказкой)")),
        ("⌥⌘Y", L("транскрипт / ответы")),
        ("⌥⌘L", L("слушать звонок: вкл / выкл")),
        ("⌥⌘T", L("спросить текстом (берёт фокус клавиатуры, Esc вернёт его)")),
        ("⌥⌘↑ / ⌥⌘↓", L("прокрутка")),
        ("⌥⌘← / ⌥⌘→", L("предыдущий / следующий ответ")),
        (L("⌃⌥⌘ + стрелки"), L("двигать окно (или тяни за капсулу сверху)")),
        ("⌥⌘⌫", L("остановить ответ и очистить экран")),
        (L("⌥⌘R дважды"), L("новое собеседование (очистить контекст)")),
        ("⌥⌘,", L("профили и настройки")),
    ] }
}

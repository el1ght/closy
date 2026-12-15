# Почему Zoom показывает Closy при демонстрации экрана

Исследование от 02.12.2026. Mac: macOS 15.5 (24F74), Zoom 7.1.9 (88375). Выводы прошлых сессий и код Closy не использовались, всё проверено отдельным тестом.

## Вывод

Это баг ScreenCaptureKit в macOS 15.5. Сценарий:

1. Приложение показывает весь экран: SCStream с фильтром по дисплею (`excludingApplications` или `excludingWindows`).
2. Во время демонстрации оно меняет фильтр через `updateContentFilter`, и новый фильтр отличается от старого.

После этого стрим перестаёт учитывать `sharingType = .none` и показывает все такие окна, в том числе Closy. Окна остаются видны до конца стрима. Спрятать их снова может только новый стрим.

Со стороны окна (то есть Closy) после утечки ничего не помогает. Проверено: переключить `sharingType` в `.readOnly` и обратно в `.none`, убрать окно и показать снова, создать новое окно. Во всех трёх случаях окно оставалось видно.

## Как проверял

- `holder.swift`: два окна NSPanel, как overlay Closy (borderless, nonactivating, уровень `.statusBar`). Розовое окно с `sharingType = .none` и оранжевое контрольное с `.readOnly`, каждое 300×200 pt. Розовое перерисовывается раз в секунду (`--redraw`). По сигналам USR1/USR2/HUP оно делает одну из трёх попыток спрятаться.
- `cap.swift`, `cap3.swift`, `cap5.swift`: захват **в отдельном процессе**, как у Zoom. В каждом кадре считаются розовые и оранжевые пиксели. Окно 300×200 даёт около 60 000 пикселей, порог «видно» равен 1000. Цвета приведены к sRGB.

Как запустить заново (нужно разрешение Screen Recording для терминала):

```sh
cd research/zoom-sck-leak
swiftc -O -swift-version 5 holder.swift -o /tmp/holder
swiftc -O -swift-version 5 cap.swift -o /tmp/cap     # аналогично cap3, cap5
/tmp/holder --redraw &
sleep 1.5
/tmp/cap                                            # cap3 и cap5 принимают PID holder: /tmp/cap3 $(pgrep -x holder)
pkill -x holder
```

## Результаты

| Способ захвата | Окно с `.none` |
|---|---|
| Новый SCStream всего экрана | не видно |
| Тот же стрим после `updateContentFilter` с **другим** фильтром | **видно** |
| `updateContentFilter` с тем же самым фильтром | не видно |
| Только `updateConfiguration` (смена fps) | не видно |
| Новый стрим после утечки | снова не видно |
| Демонстрация окна (`includingWindows`), в том числе после смены фильтра | не видно |
| Демонстрация приложения (`includingApplications`), в том числе после смены фильтра | не видно |
| `SCScreenshotManager.captureImage` | не видно |
| `CGWindowListCreateImage` (через dlsym) | не видно |
| Старый `CGDisplayStream` (через dlsym, бинарник собран с SDK 15.5) | **видно всегда** |

Пять вариантов фильтра, которые дали утечку. Каждый раз сначала шёл новый стрим с фильтром «весь экран минус Finder», затем `updateContentFilter`:

- исключить ничего;
- исключить Finder и Cursor;
- исключить только Dock;
- исключить Finder и указать `exceptingWindows` с одним окном;
- `excludingWindows` с одним окном.

Важно: если в `updateContentFilter` передать фильтр с теми же параметрами, утечки нет. Скорее всего, ScreenCaptureKit ничего не делает, когда фильтр не изменился. Поэтому тест, который «проверял updateContentFilter» тем же фильтром, мог показать, что всё в порядке.

### Вывод первого прогона (cap.swift, подписи сокращены)

```
SLSIsScreenWatcherPresent before any capture: true
display 1 1512x982 pt; shareable windows listed for holder: wid=29324 300x200, wid=29325 300x200
[SCStream 1: just started (display filter, excluding 1 app)] frames=29  magenta=0  orange=60522  -> absent
[SCStream 1: after updateContentFilter (exclude 2 apps)] frames=70  magenta=59854  orange=60156  -> VISIBLE
[SCStream 1: after updateContentFilter back to the first filter] frames=35  magenta=59997  orange=60454  -> VISIBLE
[SCStream 1: after updateConfiguration (half size)] frames=10  magenta=14997  orange=15104  -> VISIBLE
[SCStream 1: after updateContentFilter (exclude nothing)] frames=27  magenta=14997  orange=15104  -> VISIBLE
[SCStream 2: fresh stream, same first filter] frames=24  magenta=0  orange=60454  -> absent
[SCScreenshotManager] magenta=0  orange=60454  -> absent
[CGWindowListCreateImage] magenta=0  orange=241800  -> absent
[CGDisplayStream] start err=0 frames=10  magenta=59624  orange=60350  -> VISIBLE
```

### Попытки спрятаться после утечки (cap3.swift, подписи сокращены)

```
[mitigation: fresh stream]                                  magenta=0      -> absent
[mitigation: after the leaking update]                      magenta=59997  -> VISIBLE
[mitigation: holder flipped sharingType readOnly->none]     magenta=59699  -> VISIBLE
[mitigation: holder ordered the window out and in]          magenta=59997  -> VISIBLE
[mitigation: holder replaced it with a new window]          magenta=59997  -> VISIBLE
```

## Что делает Zoom 7.1.9

Это статический разбор бинарников в `/Applications/zoom.us.app`.

- Экран снимает отдельный процесс `Frameworks/CptHost.app`. Он собран с SDK 26.2, минимальная версия macOS 11.0, ScreenCaptureKit подключён weak.
- В CptHost есть оба пути захвата: ScreenCaptureKit (`cpt_sck_stream`, `startSCKStream`) и старый `CGDisplayStreamCreate` (очередь `us.zoom.displaystreamqueue`). Утечку дают оба.
- Какие фильтры использует CptHost:
  - `initWithDisplay:excludingApplications:exceptingWindows:` для всего экрана;
  - `initWithDisplay:includingApplications:exceptingWindows:` для приложения;
  - `initWithDisplay:includingWindows:` для окна.
- Работающий стрим CptHost меняет через `updateContentFilter:completionHandler:`. Это делают его собственные методы `updateContentFilter:windowList:excludeDesktopWindow:onScreenWindowsOnly:objType:` и `updateContentFilter:winList:objType:`, а также `updateSCKStream:`. Значит, код, который запускает баг, в Zoom есть.
- В Zoom есть настройка «Screen capture mode» (`ShareCaptureMode`, `LegacyCaptureMode`). Варианты: Auto, «Previous operating systems», «Capture with window filtering», «Advanced capture with/without window filtering».

## Что не проверено

- В какой момент Zoom вызывает `updateContentFilter` во время демонстрации. Предположение: когда появляются или пропадают его собственные окна (панель управления, чат, видео), которые он исключает из демонстрации. Трассировкой Zoom это не подтверждено.
- Какой режим захвата выбран в Zoom на этом Mac. Настройки Zoom лежат в зашифрованной базе, логи Zoom (`*.log.zenc`) тоже зашифрованы.
- Как это проверить на самом Zoom: зайти в ту же встречу со второго устройства, показать весь экран, открыть и закрыть окна Zoom (например, чат) и посмотреть, появится ли тестовое окно или Closy.
- Не проверял macOS 26 и другие версии 15.x.

## Ещё нашёл

- **Логи сессий Closy** (`~/Library/Application Support/Closy/sessions/`). Глаз был включён («share visibility: VISIBLE»):
  - в 11:06:24, сессия `2026-12-02_11-05.md`, до конца сессии не выключен;
  - с 11:16:52 до 11:36:31, сессия `2026-12-02_11-16.md`.

  В эти минуты Closy был виден в любой демонстрации, баг тут ни при чём. Когда именно Closy увидели в Zoom, по логам не установить.
- **Детектор демонстрации срабатывает ложно.** `SLSIsScreenWatcherPresent`, на котором держится детектор в `Stealth.swift`, вернул `true`, когда Zoom не был запущен и тест ещё ничего не снимал. Поэтому записи «screen capture started» при каждом запуске Closy и пометки «(a screen capture is running)» в логах ничего не доказывают. Кто держит watcher, не выяснено.
- **Комментарий в `Sources/Closy/Stealth.swift` неверен.** В незакоммиченной правке сказано, что вызов `updateContentFilter` Zoom проверяли и окно осталось скрытым. Замеры выше это опровергают, если фильтр отличается. Текст в Settings («в Meet, Zoom, Teams окна нет») из-за этого вводит в заблуждение.

## Что можно сделать

- **Пользователю сейчас:** в Zoom показывать конкретное окно или приложение, а не весь экран. В тесте этот режим не дал утечки даже после смены фильтра. Перезапуск демонстрации прячет Closy только до следующей смены фильтра.
- **В Closy:** через `sharingType` это не починить, после утечки окно видно при любых действиях со стороны окна. Остаётся, например, полностью убирать окно на время демонстрации. Для этого сначала нужен надёжный детектор: текущий срабатывает ложно. Варианты не проработаны.
- **В Apple:** баг уже описан на форуме (FB21115847). Можно отправить свой репорт со ссылкой на этот тест.
- Код Closy в ходе исследования не менялся.

## Источники

- Apple Developer Forums 808016 (ноябрь 2025): после смены «Capture Type» или «Exclude sample from stream» в Apple-примере окно с NSWindowSharingNone появляется в стриме, после Stop/Start снова пропадает. Ответ Apple DTS: «Our engineering teams need to investigate this issue». Автор отправил FB21115847. https://developer.apple.com/forums/thread/808016
- Apple Developer Forums 792152 (июль 2025): «macOS 15.4+, NSWindow with kCGWindowSharingStateSharingNone still captured by ScreenCaptureKit». Ответ Apple DTS: «At this time there are no public APIs for preventing screen capture». https://developer.apple.com/forums/thread/792152
- Разбор JobPath (сторонний, не проверен): https://www.producthunt.com/p/jobpath/how-apps-hide-windows-from-screen-capture-and-what-broke-in-macos-15 и https://habr.com/post/1025310/
- Режимы захвата Zoom (University of Delaware): https://ats.udel.edu/?p=8343

## Проверено и не подошло: маска с `preventsCapture` (02.12.2026, позже в тот же день)

Идея была такая: содержимое окна закрыть маской из `AVSampleBufferDisplayLayer` с `preventsCapture = true` (публичный API, macOS 10.15+). В захвате это работает. Замер из отдельного процесса (`holder2.swift`/`holder3.swift` + `cap6.swift`; окна над голубой подложкой; «скрыт» значит 100 % голубого на месте окна; holder запускать с `--redraw`, без перерисовки утечка не воспроизводится):

| Вариант окна | Новый SCStream | После `updateContentFilter` | SCScreenshotManager | CGDisplayStream |
|---|---|---|---|---|
| `.none`, обычный слой | скрыт | **виден** | скрыт | **виден** |
| сам защищённый AV-слой | скрыт | скрыт | скрыт | скрыт |
| обычный слой с маской из защищённого AV-слоя | скрыт | скрыт | скрыт | скрыт |
| маска из НЕзащищённого AV-слоя (контроль) | виден | виден | виден | виден |
| подслой защищённого AV-слоя | виден | виден | виден | виден |
| `disableUpdateMask` 0x2 / 0x10 / 0x12 (приватное свойство CALayer) | виден | виден | виден | виден |

**Почему не подошло.** Пока идёт любой захват, macOS убирает защищённое содержимое и с экрана самого пользователя. С маской в Closy overlay пропал у пользователя во время демонстрации, а окно Settings стало пустым. Проверка `holder4.swift` + `cap7.swift`: пользователь смотрел на экран, пока шёл захват. Квадрат пропадал во всех четырёх фазах: стрим всего экрана, тот же стрим после смены фильтра (перед исчезновением на секунду мигает), стрим одного чужого окна (Discord) и CGDisplayStream. Без захвата он виден. Программно этого не узнать: `outputObscuredDueToInsufficientExternalProtection`, `isReadyForDisplay` и статус рендерера не менялись ни в одной фазе.

Урок для следующих проверок: видимость на экране смотреть **во время** захвата, а не без него.

**Уровни окна тоже не помогают** (`holder5.swift`): окна с `.none` на уровнях statusBar, screenSaver, assistiveTechHigh, cursor, overlay, dragging и maximum видны после `updateContentFilter` и в CGDisplayStream.

**Итог.** На том же дисплее нет известного способа, при котором окно видно пользователю и скрыто от захвата после смены фильтра или от CGDisplayStream. `sharingType = .none` остаётся единственным слоем. Самопроверка (`Closy --stealth-test`, кнопка в Settings) теперь показывает строку «после смены фильтра (как Zoom)», и там `sharingType` честно даёт «ВИДНО».

<p align="center">
  <img src="screenshots/appicon.png" width="128" alt="ChargeRest">
</p>

<h1 align="center">ChargeRest</h1>

<p align="center">
  Лимит заряда для MacBook на Apple Silicon. Батарея отдыхает, Mac работает от сети.<br>
  <a href="#english">English below</a>
</p>

<p align="center">
  <img src="screenshots/1-charging-dark.png" width="300" alt="Зарядка до лимита">
  &nbsp;
  <img src="screenshots/2-holding-dark.png" width="300" alt="Лимит достигнут">
</p>

## Зачем

Литий-ионная батарея стареет быстрее всего, когда долго стоит на 100%. Если Mac почти всегда
у розетки, ChargeRest останавливает зарядку на выбранном уровне (например, 80%): дальше Mac
питается напрямую от адаптера, а батарея не заряжается и не разряжается.

## Возможности

- **Лимит 50–100%**: пресеты или точная настройка ручкой на кольце.
- **Не перезаряжает во сне.** Служба следит за сном и ночными «тёмными» пробуждениями macOS; с
  закрытой крышкой Mac тихо просыпается ровно к лимиту.
- **Живая панель:** сколько ватт приходит от адаптера, сколько тратит Mac и сколько идёт в батарею,
  обновление каждую секунду.
- **Зарядить до 100% один раз** — перед поездкой, потом снова лимит.
- **Разряжать до лимита**: если заряд выше лимита, Mac работает от батареи, не отключая адаптер.
- **Здоровье, циклы, температура** батареи.
- Команда `chargerest` для терминала.
- Почти не тратит ресурсы: ~0% CPU, около 12 МБ памяти.

## Требования

- MacBook на Apple Silicon (M1 и новее)
- macOS 14 Sonoma или новее

## Установка

1. Скачайте `ChargeRest-<версия>.zip` из [Releases](../../releases/latest) и распакуйте.
2. Перенесите **ChargeRest** в папку «Программы».
3. Откройте. Если macOS пишет, что не может проверить разработчика:
   **Системные настройки → Конфиденциальность и безопасность → «Всё равно открыть»**.
4. В панели нажмите **«Установить»** и введите пароль администратора — это ставит фоновую службу,
   которая управляет зарядкой.

Совет: выключите «Оптимизированную зарядку» macOS (Системные настройки → Аккумулятор → ⓘ у
«Состояние аккумулятора»). Она может сама включить зарядку до 100%, пока Mac спит.

## Безопасность и прозрачность

ChargeRest просит пароль, потому что управлять зарядкой может только системная служба. Вот всё,
что она делает:

| | |
|---|---|
| **Что меняет** | Только ключи зарядки в контроллере питания (SMC): «пауза зарядки» и «работа от батареи при подключённом адаптере». Больше ничего в системе |
| **Что ставит** | `/Library/LaunchDaemons/com.chargerest.daemon.plist`, `/Library/Application Support/ChargeRest/` (служба, настройки, журнал), `/usr/local/bin/chargerest` |
| **Права** | Папка службы принадлежит root и закрыта для записи другим программам; настройки может менять только администратор |
| **Интернет** | Не использует. Ни аналитики, ни телеметрии |
| **Журнал** | Все решения службы пишутся в `/Library/Application Support/ChargeRest/daemon.log` |

Проверить архив: сравните `shasum -a 256 ChargeRest-<версия>.zip` с `SHA256SUMS.txt` в релизе.

## Открытый код службы

Всё, что работает с правами администратора, лежит в этом репозитории открыто: служба
(`src/Daemon`, `src/Common`), установщик (`scripts/install_helper.sh`) и удаление (`uninstall.sh`).
Закрыт только код самого приложения в строке меню, а оно работает с обычными правами.

| Файл | Что внутри |
|---|---|
| `src/Common/smc.c`, `SMC.swift` | Чтение и запись ключей контроллера питания |
| `src/Common/ChargeHardware.swift` | Какие именно ключи пишутся: `CHTE`, `CH0B`, `CH0C` (пауза зарядки), `CHIE`, `CH0I` (работа от батареи) |
| `src/Common/Policy.swift` | Когда заряжать, а когда стоять на паузе |
| `src/Daemon/main.swift` | Служба: события питания, сна и пробуждения |
| `tests/PolicyTests.swift` | Тесты, включая повтор реальных ночных журналов зарядки |

**Как убедиться, что в релизе именно этот код.** Сборка службы воспроизводима: из одного кода
получается побайтно одинаковый файл. Нужен Xcode той же версии, что в `TOOLCHAIN.txt`.

```bash
git clone <адрес этого репозитория> && cd ChargeRest
git checkout v<версия>       # та же версия, что установлена
make                         # сборка службы и тесты
make verify                  # сравнить с установленной службой
# или со службой из скачанного архива:
make verify BIN=/путь/к/ChargeRest.app/Contents/Helpers/chargerestd
```

`make verify` убирает цифровые подписи у обоих файлов и сравнивает остальное. Совпадение значит,
что установленная служба собрана ровно из этого кода.

## Удаление

В приложении: **Настройки → Служба → «Удалить»**. Или в терминале:

```bash
sudo "/Applications/ChargeRest.app/Contents/Resources/uninstall.sh" --all
```

Служба вернёт стандартную зарядку macOS и удалит все свои файлы.

## Терминал

```bash
chargerest                     # состояние батареи, лимита и службы
chargerest set 80              # лимит 50…100 (100 = без лимита)
chargerest boost               # один раз до 100%
chargerest discharge on|off    # разряжать до лимита
chargerest log                 # журнал службы
chargerest help                # все команды
```

## Вопросы

**Батарея на лимите вообще не работает?** Да: Mac питается от адаптера, ток через батарею около
нуля. Она только медленно стареет от времени — при 80% заметно медленнее, чем при 100%.

**Заряд выше лимита и не снижается.** Лимит запрещает заряжать выше, но не разряжает. Поработайте
от батареи или включите «Разряжать до лимита».

**Иконка macOS пишет «не заряжается», а ChargeRest — «Заряжается».** ChargeRest читает ток из
контроллера питания каждую секунду, а macOS обновляет свой значок раз в 20–60 секунд. Через
минуту они совпадут.

**Раньше программа называлась ChargeLimit.** Новая версия сама перенесёт настройки и удалит старую.

## Ошибки и предложения

Пишите в [Issues](../../issues): модель Mac, версию macOS и, если можно, последние строки
`chargerest log`.

## Лицензия

ChargeRest бесплатен. Код службы открыт для проверки, код приложения закрыт. Подробности — в
[LICENSE.txt](LICENSE.txt).

---

<a id="english"></a>

## English

**ChargeRest** keeps the battery of an Apple Silicon MacBook at a chosen level (50–100%). At the
limit, charging pauses and the Mac runs straight from the adapter, so the battery rests instead
of sitting at 100%.

- Limit 50–100%, presets or a draggable handle on the ring
- No overshoot during sleep: the service tracks sleep and macOS dark wakes; with the lid closed it
  schedules a silent wake exactly at the limit
- Live power flow (adapter → Mac → battery) every second
- Charge to 100% once, discharge to the limit while plugged in
- Battery health, cycle count, temperature; `chargerest` CLI
- ~0% CPU, ~12 MB memory, no network access, no analytics

**Requirements:** Apple Silicon (M1 or newer), macOS 14+.

**Install:** download the zip from [Releases](../../releases/latest), move ChargeRest to
Applications, open it (if macOS blocks it: System Settings → Privacy & Security → Open Anyway),
then click **Install** and enter your administrator password to install the background service.

**What the service does:** it only writes the charging keys of the SMC (charge pause and adapter
bypass). Files: `/Library/LaunchDaemons/com.chargerest.daemon.plist`,
`/Library/Application Support/ChargeRest/`, `/usr/local/bin/chargerest`. Uninstall from the app
(Settings → Service → Remove) or with
`sudo /Applications/ChargeRest.app/Contents/Resources/uninstall.sh --all`.

**Open service source:** everything that runs as root (the service, installer and uninstaller) is
in this repository. The build is reproducible: check out the release tag, use the Xcode version in
`TOOLCHAIN.txt`, run `make && make verify` to compare your build with the installed service
(`make verify BIN=…/ChargeRest.app/Contents/Helpers/chargerestd` for a downloaded release). The
menu bar app itself runs without special rights and is closed source.

Free to use. See [LICENSE.txt](LICENSE.txt).

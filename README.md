<div align="center">

# Music Notch

**Your music, right where you can see it.**

A small native macOS player that brings the current track and playback controls to your MacBook's notch.

[Download Music Notch](https://github.com/sodik4647-hub/music-notch/raw/refs/heads/main/Music-Notch.zip) · [Installation](#installation) · [Build from source](#build-from-source)

</div>

## What it does

- Shows the current track, artwork, and an animated equalizer beside the notch.
- Expands into a player with play/pause, previous and next controls, and a seekable timeline.
- Works with Yandex Music by default; turn off **Yandex Music only** in the menu bar to use other compatible system players.
- Can show or hide itself when Yandex Music starts or quits, and optionally sync likes with a Yandex Music account.
- Lives in the menu bar and can start automatically when you sign in.

## Requirements

- macOS 13 or later. A MacBook with a camera notch is recommended.
- A compatible music player. The Yandex-specific features require the Yandex Music desktop app.
- The downloadable build is for Apple silicon. Intel users can build from source on their own Mac.

## Installation

1. Download [Music-Notch.zip](https://github.com/sodik4647-hub/music-notch/raw/refs/heads/main/Music-Notch.zip), unzip it, and move **Music Notch.app** to your Applications folder.
2. Open the app. It appears as a music note in the menu bar. If Yandex Music is not running, the island may be hidden until you start it. Use the menu bar icon to show it or change the player filter.
3. The app is ad-hoc signed, not notarized by Apple. macOS may block its first launch. If you trust the download, open **System Settings → Privacy & Security** and use **Open Anyway**, then confirm.
4. **Launch at login is enabled by default.** You can turn it off from the music-note menu. Quit the app from the same menu.

The equalizer may ask for permission to record system audio. Audio is analyzed locally for the visualization.

## Yandex Music likes

Choose **Connect Yandex Music (likes)…** from the menu bar and follow the prompts. This optional feature asks you to paste an OAuth token or redirect URL; treat it like a password and do not share it. The token is stored in a local file at ~/Library/Application Support/MusicNotch/yandex_token, with permissions restricted to your user account. Disconnecting the account removes that file. The app contacts Yandex services to authenticate, look up tracks, and synchronize likes.

## Build from source

Install Apple's Command Line Tools (xcode-select --install), then run:

    git clone https://github.com/sodik4647-hub/music-notch.git
    cd music-notch
    bash build.sh

The bundled adapter.zip is unpacked automatically on the first build. The script builds and ad-hoc signs Music Notch.app for the current Mac's architecture. Move the app to Applications before launching it so that launch at login points to its permanent location.

## How it works

Music Notch is written in Swift and SwiftUI. It uses [MediaRemote Adapter](https://github.com/ungive/mediaremote-adapter) to read system Now Playing information and send playback commands. The adapter uses private macOS APIs; playback support can change with macOS updates or differ between players.

## License

Music Notch is available under the [MIT License](LICENSE). The bundled MediaRemote Adapter is separately licensed under the [BSD 3-Clause License](ADAPTER-LICENSE.txt).

---

# Music Notch — на русском

**Ваша музыка всегда на виду.**

Небольшой нативный плеер для macOS, который показывает текущий трек и элементы управления воспроизведением у выреза камеры MacBook.

[Скачать Music Notch](https://github.com/sodik4647-hub/music-notch/raw/refs/heads/main/Music-Notch.zip) · [Установка](#установка) · [Сборка из исходного кода](#сборка-из-исходного-кода)

## Возможности

- Показывает текущий трек, обложку и анимированный эквалайзер рядом с вырезом камеры.
- Разворачивается в плеер с кнопками воспроизведения и паузы, переключения треков и шкалой для перемотки.
- По умолчанию работает с Яндекс Музыкой. Чтобы использовать другие совместимые системные плееры, отключите **Yandex Music only** в меню строки состояния.
- Может показываться или скрываться при запуске и закрытии Яндекс Музыки; при желании можно подключить синхронизацию лайков с аккаунтом Яндекс Музыки.
- Находится в строке состояния и может автоматически запускаться при входе в систему.

## Требования

- macOS 13 или новее. Рекомендуется MacBook с вырезом для камеры.
- Совместимый музыкальный плеер. Для функций Яндекс Музыки требуется её настольное приложение.
- Готовая сборка предназначена для Apple Silicon. Пользователи Intel могут собрать приложение из исходного кода на своём Mac.

## Установка

1. Скачайте [Music-Notch.zip](https://github.com/sodik4647-hub/music-notch/raw/refs/heads/main/Music-Notch.zip), распакуйте архив и переместите **Music Notch.app** в папку «Программы».
2. Откройте приложение. В строке состояния появится значок ноты. Если Яндекс Музыка не запущена, островок может оставаться скрытым до её запуска. Через значок в строке состояния можно показать его или изменить фильтр плеера.
3. Приложение подписано локальной подписью ad-hoc и не прошло нотариализацию Apple. macOS может заблокировать первый запуск. Если вы доверяете загрузке, откройте **Системные настройки → Конфиденциальность и безопасность**, нажмите **«Всё равно открыть»** и подтвердите действие.
4. **Автозапуск при входе в систему включён по умолчанию.** Его можно отключить в меню значка ноты. Полностью завершить приложение можно там же.

Для работы эквалайзера приложение может запросить разрешение на запись системного аудио. Аудио анализируется локально для визуализации.

## Лайки Яндекс Музыки

Выберите **Connect Yandex Music (likes)…** в меню строки состояния и следуйте инструкциям. Для этой необязательной функции нужно вставить OAuth-токен или адрес перенаправления; обращайтесь с токеном как с паролем и никому его не передавайте. Токен хранится в локальном файле `~/Library/Application Support/MusicNotch/yandex_token`, доступ к которому ограничен вашей учётной записью. При отключении аккаунта файл удаляется. Приложение обращается к сервисам Яндекса для авторизации, поиска треков и синхронизации лайков.

## Сборка из исходного кода

Установите инструменты командной строки Apple (`xcode-select --install`), затем выполните:

```sh
git clone https://github.com/sodik4647-hub/music-notch.git
cd music-notch
bash build.sh
```

При первой сборке вложенный архив `adapter.zip` распаковывается автоматически. Скрипт собирает и подписывает локальной подписью ad-hoc приложение Music Notch.app для архитектуры текущего Mac. Перед запуском переместите приложение в папку «Программы», чтобы автозапуск ссылался на его постоянное расположение.

## Принцип работы

Music Notch написан на Swift и SwiftUI. Он использует [MediaRemote Adapter](https://github.com/ungive/mediaremote-adapter), чтобы получать системную информацию о воспроизведении и отправлять команды плееру. Адаптер использует закрытые API macOS, поэтому поддержка воспроизведения может измениться после обновлений системы или отличаться в разных плеерах.

## Лицензия

Music Notch распространяется по [лицензии MIT](LICENSE). Входящий в комплект MediaRemote Adapter распространяется отдельно по [лицензии BSD 3-Clause](ADAPTER-LICENSE.txt).

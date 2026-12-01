# Голосовое управление State Helper

Готовый комплект для Windows x86 (32 бита): Vosk 0.3.32, русская модель
`vosk-model-small-ru-0.22` и зависимость Effil из проверяемой игровой установки.
Обработка речи выполняется локально.

## Установка

1. Скопируйте четыре DLL из этой папки в `moonloader/State Helper/Voice/`.
2. Скопируйте папку `model` целиком в `moonloader/State Helper/Voice/model/`.
3. Если Effil ещё не установлен, скопируйте `dependencies/effil/effil.lua` и
   `dependencies/effil/libeffil.dll` в `moonloader/lib/`. Здесь находится Lua-обёртка
   с версией API `0.1.0`; точная версия нативной сборки не установлена.
   Существующий работающий Effil заменять не требуется.
4. Перезагрузите State Helper, включите голосовое управление в настройках,
   выберите микрофон и проверьте назначенную клавишу. Диагностика: `/shvoice`.

Итоговая структура:

```text
moonloader/
  lib/
    effil.lua
    libeffil.dll
  State Helper/
    Voice/
      libvosk.dll
      libgcc_s_sjlj-1.dll
      libstdc++-6.dll
      libwinpthread-1.dll
      model/
        am/final.mdl
        conf/...
        graph/...
        ivector/...
```

Не добавляйте лишнюю папку `vosk-model-small-ru-0.22` между `model` и `am`.
Нужна версия State Helper с модулем `sh_voice`; этот комплект содержит ресурсы,
а не обновление основного Lua-скрипта. MoonLoader, mimgui и остальные базовые
библиотеки хелпера устанавливаются отдельно.

## Проверки и ошибки

- Все пять DLL комплекта проверены по PE Machine: `0x014c` (x86).
- Полный список файлов, размеров и SHA256 находится в `manifest.json`.
- `graph/words.txt` в официальной малой модели отсутствует. Это необязательный
  словарь для подсказок редактора; для распознавания он не нужен.
- При ошибке загрузки проверьте путь, наличие всех DLL и архитектуру x86.
- При ошибке микрофона выберите доступное устройство и разрешите настольным
  приложениям доступ к микрофону в настройках Windows.
- Эти ресурсы взяты из текущей установки пользователя. Проверка структуры и
  хешей не заменяет проверку распознавания непосредственно в игре.

## Источники и лицензии

- [Vosk win32 0.3.32](https://github.com/alphacep/vosk-api/releases/tag/v0.3.32),
  [исходники Vosk](https://github.com/alphacep/vosk-api/tree/v0.3.32): Apache-2.0.
- [Русская малая модель 0.22](https://alphacephei.com/vosk/models): Apache-2.0.
  Исходный README модели сохранён в `model/README`.
- GCC runtime: GPL-3.0 с GCC Runtime Library Exception 3.1;
  [исходники GCC](https://gcc.gnu.org/git.html).
- winpthreads: условия и уведомления из
  [mingw-w64](https://github.com/mingw-w64/mingw-w64/tree/master/mingw-w64-libraries/winpthreads).
- [Effil](https://github.com/effil/effil): MIT.

Полные тексты лицензий и уведомлений находятся в `licenses/`.

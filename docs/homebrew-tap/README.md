# Собственный Homebrew Tap для AliSnow

Так как AliSnow распространяется с бесплатной ad-hoc подписью без нотаризации Apple, официальный репозиторий `homebrew/homebrew-cask` не примет cask. Вместо него можно за 2 минуты поднять собственный tap.

## 1. Создай репозиторий tap на GitHub

1. Создай публичный репозиторий **`Alizhan-T/homebrew-tap`** на GitHub.
2. Скопируй файл [Casks/alisnow.rb](./Casks/alisnow.rb) в корень этого репозитория по пути `Casks/alisnow.rb`.
3. В файле `Casks/alisnow.rb` подставь актуальные `version` и `sha256` из файла `SHA256SUMS.txt` последнего релиза на [GitHub Releases](https://github.com/Alizhan-T/AliSnow/releases).

## 2. Как пользователи будут устанавливать AliSnow

```bash
brew tap Alizhan-T/tap
brew install --cask alisnow
```

Если пользователь хочет сразу установить без карантина macOS (чтобы не нажимать «Всё равно открыть» вручную):

```bash
brew install --cask --no-quarantine Alizhan-T/tap/alisnow
```

## 3. Обновление при каждом новом релизе

После выхода тега `vX.Y.Z`:
1. Скопируй хэш из `SHA256SUMS.txt` в релизе.
2. Обнови `version` и `sha256` в `Alizhan-T/homebrew-tap/Casks/alisnow.rb` и запушь в `main`.
3. Пользователи обновятся командой `brew upgrade --cask alisnow`.

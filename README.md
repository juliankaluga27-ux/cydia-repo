# Cydia Repo

Repozytorium DEB dla własnych projektów udostępniane przez GitHub Pages.

| Kanał | Adres względny | Zgodne środowisko |
| --- | --- | --- |
| Rootful | `/rootful/` | Cydia i inne klienty APT w środowisku rootful. Pakiety mają architekturę APT `iphoneos-arm`. Wymaganą architekturę CPU i wersję iOS wskazuje karta pakietu. |
| Rootless | `/rootless/` | Sileo i Zebra w środowisku rootless. Pakiety mają architekturę APT `iphoneos-arm64` oraz pliki pod `/var/jb`. |

Skopiuj pełny adres kanału ze strony i dodaj go w menedżerze pakietów. Pakiet ARMv7 przeznaczony dla iOS 9 pojawi się w sekcji rootful. Wybieraj pakiety zgodne z urządzeniem i zainstalowanym systemem. Obsługa HTTPS zależy od systemu, certyfikatów i wersji klienta. Instalacja na fizycznych urządzeniach wymaga osobnego sprawdzenia.

## Orbita Arcade

Orbita jest w obu kanałach. Dodaj adres, odśwież źródła i wyszukaj `Orbita Arcade`:

- **Rootful** (`https://juliankaluga27-ux.github.io/cydia-repo/rootful/`): wersja Legacy ARMv7 dla iOS 9–10 (np. iPad mini 1) i wersja Modern ARM64 dla iOS 11+ (unc0ver, checkra1n, Taurine, palera1n -f).
- **Rootless** (`https://juliankaluga27-ux.github.io/cydia-repo/rootless/`): wersja Modern ARM64 dla iOS 15+ (Dopamine, palera1n) w Sileo lub Zebrze.

Bez jailbreaku dodaj w Feather, KSign, AltStore lub SideStore źródło `https://juliankaluga27-ux.github.io/cydia-repo/altstore.json`.

Jeżeli odświeżanie zwraca błąd, sprawdź komunikat Cydii i datę na urządzeniu. Pliki DEB są też w [wydaniach Orbity na GitHubie](https://github.com/juliankaluga27-ux/Orbita-Arcade/releases).

## Skok

Skok (angielski, muzyka i matematyka offline) jest w obu kanałach:

- **Rootful** (`https://juliankaluga27-ux.github.io/cydia-repo/rootful/`): wersja Legacy ARMv7 dla iOS 9–10 (np. iPad mini 1, Phœnix lub h3lix) i wersja Modern ARM64 dla iOS 11+ (unc0ver, checkra1n, Taurine i inne jailbreaki rootful). Cydia sama pokaże tę, która pasuje do systemu.
- **Rootless** (`https://juliankaluga27-ux.github.io/cydia-repo/rootless/`): wersja Modern ARM64 dla iOS 15+ (Dopamine, palera1n rootless) w Sileo lub Zebrze.

Pliki DEB są też w [wydaniach Skoku](https://github.com/juliankaluga27-ux/Skok/releases). Do podpisywania IPA w Feather, KSign lub ESign służy źródło [iosign-repo](https://juliankaluga27-ux.github.io/iosign-repo/).

## Strażnik – kontrola rodzicielska na starszym iPadzie

Dodaj adres `https://juliankaluga27-ux.github.io/cydia-repo/rootful/` w Cydii i wyszukaj `Strażnik`. Tweak blokuje aplikacje kodem z trzema poziomami uprawnień (admin ma wszystkie), pilnuje limitów czasu i godzin oraz pozwala dodawać czas w granicach ustalonych przez admina. Po instalacji otwórz Ustawienia → Strażnik i ustaw kod admina. Wymaga ARMv7, iOS 9 i jailbreaku rootful. Kod źródłowy i pliki DEB są w repozytorium [juliankaluga27-ux/Straznik](https://github.com/juliankaluga27-ux/Straznik).

## Dodawanie pakietu

W repozytorium projektu opublikuj GitHub Release z plikiem DEB. Do katalogu dodaj regułę wskazującą repozytorium, plik, kanał, architekturę, minimalne wymagania i opcjonalną ikonę.

```json
{
  "repositories": [
    {
      "repo": "OWNER/orbita-arcade",
      "allow_prerelease": true,
      "packages": [
        {
          "asset": "Orbita-*-Legacy-ARMv7.deb",
          "channel": "rootful",
          "architecture": "iphoneos-arm",
          "cpu": "armv7",
          "min_ios": "9.0",
          "icon": "assets/CydiaIcon.png"
        }
      ]
    }
  ]
}
```

Domyślnie generator zachowuje trzy ostatnie stabilne publiczne wydania zawierające pakiet DEB. `keep_releases` zmienia tę liczbę, a `allow_prerelease` uwzględnia również wydania beta. Opcjonalne `tags` wskazuje konkretne wydania. `sha256` przypina sumę kontrolną pliku. `max_ios` dokumentuje górną granicę zgodności. Nazwę, identyfikator, opis, zależności instalatora i wersję generator odczytuje z metadanych DEB.

## Publikacja

W ustawieniach GitHub Pages wybierz GitHub Actions. Workflow przeprowadza testy i generuje kanały `Packages`, `Packages.gz`, `Packages.bz2` oraz `Release` z sumami kontrolnymi. Uruchamia się po zmianie głównej gałęzi, co pół godziny oraz na żądanie. Opcjonalne zdarzenie `repository_dispatch` typu `package-released` pozwala projektom uruchomić aktualizację natychmiast. Do działania harmonogramu wystarcza token udostępniany przez Actions dla tego repozytorium. Do wywołania w innym repozytorium potrzebne jest uprawnione poświadczenie przechowywane jako sekret GitHub.

Publikacja używa oryginalnych plików DEB z zatwierdzonych publicznych wydań. Indeksy zawierają MD5, SHA1, SHA256 i SHA512. Pliki Release nie mają podpisu OpenPGP, więc klient wymagający podpisanych źródeł może odrzucić repozytorium. Starsze APT może wymagać zgodnego formatu pliku DEB, np. gzip użytego w pakiecie legacy.

## Testy lokalne

```sh
python3 -m unittest discover -s scripts -p 'test_*.py'
python3 scripts/build.py --base-url https://OWNER.github.io/cydia-repo
```

Do symulacji bez dostępu do GitHuba użyj argumentu `--local OWNER/REPO=KATALOG`. Testy sprawdzają rozpoznanie kanału, rozpakowanie indeksów, sumy kontrolne, powtarzalność generacji i odrzucenie pliku z błędną strukturą rootless.

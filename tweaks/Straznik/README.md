# Strażnik – kontrola rodzicielska (iOS 9, ARMv7, rootful)

Tweak blokuje wybrane aplikacje kodem. Są trzy poziomy uprawnień. Tweak pilnuje też limitów czasu i dozwolonych godzin.

## Poziomy

| Poziom | Domyślna nazwa | Co może |
| --- | --- | --- |
| 1 | Dziecko | To, na co pozwoli admin |
| 2 | Opiekun | To, na co pozwoli admin (domyślnie może dodać do 30 min dziennie) |
| 3 | Admin | Wszystko: jedyny dostęp do ustawień Strażnika, brak limitów, dowolne dodawanie czasu |

Kod wyższego poziomu otwiera też aplikacje niższych poziomów.

## Pierwsze uruchomienie

1. Zainstaluj pakiet w Cydii i zrób respring.
2. Otwórz Ustawienia → Strażnik i ustaw kod admina (4–8 cyfr).
   Od tej chwili aplikacje Ustawienia i Cydia wymagają kodu admina.
3. W „Kody dostępu” ustaw kody poziomów 1 i 2.
4. W „Poziomy uprawnień” ustal dla każdego poziomu:
   - nazwę,
   - łączny limit dzienny, także osobny na każdy dzień tygodnia,
   - dozwolone godziny,
   - czy może dodawać czas i ile minut dziennie najwyżej,
   - czy może odblokować aplikację poza godzinami.
5. W „Reguły aplikacji” wybierz dla każdej aplikacji:
   - wymagany kod,
   - limit dzienny i limity na dni tygodnia,
   - godziny,
   - blokadę usuwania,
   - kto może dodać czas,
   - czy czas aplikacji wlicza się do limitu poziomu.
6. „Dzisiaj” pokazuje dzisiejsze użycie. Admin może tam dodać czas poziomowi albo aplikacji.

## Jak to działa na iPadzie

- Po stuknięciu chronionej aplikacji pojawia się klawiatura z kodem.
- Gdy skończy się czas albo dozwolone godziny, aplikację zakrywa ekran „Zablokowane”. Masz wtedy dwa przyciski:
  - „Wyjdź”,
  - „Dodaj czas”. Ktoś z uprawnieniem wpisuje swój kod i wybiera minuty, najwyżej tyle, ile pozwolił admin. Admin może też wybrać „Bez limitu”.
- Odblokowanie zostaje ważne przez ustawioną liczbę minut po wyjściu z aplikacji. Zablokowanie ekranu zawsze je kasuje.
- Po 5 błędnych kodach klawiatura blokuje się na minutę.

## Zdalny panel (od 1.1.0)

Pliki serwera są w katalogu `server/`: PHP, MySQL i konta użytkowników. Instrukcja jest w `server/INSTRUKCJA.txt`.

Jak zacząć:

1. Na iPadzie otwórz Ustawienia → Strażnik i włącz „Zdalny panel”.
2. W panelu w przeglądarce dodaj iPada kodem urządzenia i kodem admina.

iPad synchronizuje się z serwerem co minutę. W zakładce „Szybko” zmienisz poziom kodu i limit aplikacji, dodasz czas na dziś i zmienisz nazwy poziomów.

## Gdy zapomnisz kodu admina

1. Uruchom tryb bezpieczny Substrate.
2. Odinstaluj pakiet albo usuń plik `/var/mobile/Library/Preferences/pl.juliankaluga.straznik.plist`.

## Ograniczenia

- Tweak nie zablokuje pojedynczych funkcji wewnątrz innych aplikacji, np. zakupów w grze. Blokuje całe aplikacje.
- Ktoś, kto zna tryb bezpieczny Substrate albo ma dostęp przez SSH, może obejść blokadę.

## Budowanie

Projekt używa Theos i SDK iPhoneOS10.3 z celem armv7 i wdrożeniem 8.0.
Plik `libobjc.A.tbd` w SDK 10.3 trzeba uzupełnić o symbole `*_stret` dla armv7.

```
make package FINALPACKAGE=1 THEOS_PLATFORM_DEB_COMPRESSION_TYPE=gzip
```

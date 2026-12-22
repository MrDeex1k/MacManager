# Informacje o komponentach zewnętrznych

Główny kod Mac Manager jest objęty [GNU AGPL v3.0 only](LICENSE). Poszczególne adaptacje zachowują licencje wskazane poniżej. Nie wymagają instalowania ani uruchamiania projektów źródłowych.

## Scroll Reverser

Źródło: [pilotmoon/Scroll-Reverser](https://github.com/pilotmoon/Scroll-Reverser/tree/187bf3945b6107cd8486327c6165f32e523535a4), rewizja 187bf3945b6107cd8486327c6165f32e523535a4. Copyright 2011 Nicholas Moore. Apache License 2.0.

Adaptowane elementy: klasyfikacja na podstawie gestów dotykowych i czasu w ScrollSourceClassifier.swift, rozdzielenie pasywnej obserwacji gestów od modyfikacji scrolla oraz kolejność transformowania reprezentacji zdarzenia i deklaracje ABI HID w MMInput.c. Zmiany: implementacja Swift, początkowy stan unknown, niezależny kontekst gestu i bezwładności przy zmianie urządzenia, zegar monotoniczny, walidacja delt, dynamiczne rozwiązywanie symboli, wątek wejścia i ograniczone odzyskiwanie tapu po timeoutach. Nie przejęto interfejsu, nazwy produktu, ikony ani ustawień Scroll Reversera.

Pełne NOTICE oraz LICENSE są w [ThirdPartyNotices.txt](MacManager/Resources/ThirdPartyNotices.txt), dołączanym również do zasobów aplikacji. Zachować ten plik przy dystrybucji źródeł i buildów.

Rozpoznawanie lokalnego źródła przewijania z 2026-10-28 inspirowane Scroll Reverser [04c167575d](https://github.com/pilotmoon/Scroll-Reverser/commit/04c167575dec79d2d17bf83948b60b8045aa6720): identyfikator nadawcy HID, właściwość przyspieszenia przewijania i klasa sterownika trackpada w IORegistry. Apache-2.0, Copyright 2011 Nicholas Moore. Własna adaptacja C/Swift: opcjonalne symbole rozwiązywane w runtime, ograniczone asynchroniczne odczyty i cache tylko w pamięci, fallback do dotychczasowej heurystyki także dla zdarzeń odtwarzanych przez sterowniki myszy bez identyfikatora HID. Nie przejęto tabel urządzeń, trwałych identyfikatorów ani prywatnego klienta Universal Control.

Decyzja o tożsamości pliku wykonywalnego jest adaptacją [1ddb2f52e8](https://github.com/pilotmoon/Scroll-Reverser/commit/1ddb2f52e85ded8f994bca7cd95979c86586a55b), Copyright 2011 Nicholas Moore, Apache-2.0.

## Stats: katalog czujników CPU i GPU

Mapowania kluczy w SensorCatalog.swift pochodzą z [Modules/Sensors/values.swift](https://github.com/exelban/stats/blob/4a19950ecb3f60db2bffc261fe459f8f63a54224/Modules/Sensors/values.swift) i wariantów w [Kit/plugins/SystemKit.swift](https://github.com/exelban/stats/blob/4a19950ecb3f60db2bffc261fe459f8f63a54224/Kit/plugins/SystemKit.swift), rewizja `4a19950ecb3f60db2bffc261fe459f8f63a54224`, MIT, Copyright (c) 2019 Serhiy Mytrovtsiy. Odczyt i UI są własną implementacją. Tekst MIT dołączono do ThirdPartyNotices.txt w aplikacji.

## Tinycast: lokalny launcher

Obsługa obrazów ze schowka obok tymczasowych plików w kontenerze aplikacji jest inspirowana zmianą Tinycast [d153da1570](https://github.com/abue-ammar/tinycast/commit/d153da1570). Copyright (C) 2026 Abue Ammar, AGPL-3.0-or-later; użyto na warunkach wersji 3. Lokalna implementacja sprawdza granice ścieżek i symlinki oraz nie zapisuje historii plików.

Źródło: [abue-ammar/tinycast](https://github.com/abue-ammar/tinycast/tree/c5cff8cbb9b7e12ac75c058da9573045c76029b7), rewizja `c5cff8cbb9b7e12ac75c058da9573045c76029b7`. Copyright (C) 2026 Abue Ammar. AGPL-3.0-or-later; adaptacja korzysta z wersji 3.

Przeniesiono `SearchRelevance.swift` (FuzzyMatch, role pól, progi i ranking) oraz `SearchScopes.swift` (zakresy katalogów aplikacji). Z `AppIndex.swift` i `SettingsPaneScanner.swift` zaadaptowano skanowanie, deduplikację bundle ID i identyfikację paneli systemowych w `ApplicationProvider.swift`. Z `HotKeyCenter.swift` pochodzi mechanizm Carbon w `LauncherHotKey.swift`; z `PalettePanel.swift` konfiguracja panelu i zasada ochrony kompozycji tekstu w `LauncherController.swift`.

Modyfikacje z 2026-09-23: wspólny kontrakt wyników Mac Managera, ranking bez zapisu zapytań i bez uczenia, anulowanie zadań, deterministyczne skanowanie i ograniczenie zagnieżdżonych pakietów, PL/EN, ograniczona lista odnośników systemowych, transakcyjna zmiana skrótu z raportowaniem błędu i pełnym wyrejestrowaniem, uproszczona paleta Liquid Glass oraz integracja z istniejącymi oknem/Dockiem/cyklem życia. Nie przeniesiono brandingu, ikon, modeli AI, runtime rozszerzeń, updatera ani magazynu schowka Tinycast.

Informacja o autorze, zmianach i pełny tekst licencji Tinycast są również dołączone do zasobów aplikacji w `ThirdPartyNotices.txt`.

Modyfikacje z 2026-10-03: cache znormalizowanych pól rankingu, asynchroniczne zapytania Spotlight z anulowaniem i limitem czasu, format czasu zgodny z preferencją 12/24h użytkownika oraz uzgadnianie skrótów usuniętych i przeniesionych aplikacji. Zmiany zaimplementowano w lokalnej adaptacji; rewizja źródłowa pozostaje bez zmian.

Rozszerzenie z 2026-09-23 (kroki 4-7): zaadaptowano modele silnika Calculator (parser, procenty, jednostki, daty/czas, formatowanie i statyczne tabele) oraz mechanizm zapytań nazw Spotlight z FileSearchService/Query. Nie przeniesiono CurrencyFeed, pobierania kursów ani historii kalkulatora. Własne preferencje personalizacji i integracja schowka wykorzystują istniejące usługi Mac Managera. Wiele skrótów ma odrębne identyfikatory Carbon.

Tabele `CountryZoneData.generated.swift` i `CurrencyData.generated.swift` zawierają dane Unicode CLDR (nazwy krajów i walut) oraz IANA zone.tab (mapowanie stref). Licencja Unicode V3 z https://www.unicode.org/license.txt jest dołączona do zasobów aplikacji. Dane stref IANA pochodzą z domeny publicznej: https://www.iana.org/time-zones.

Adaptacja z 2026-10-12: rozróżnienie bitów i bajtów szybkości transferu w CalcUnitCatalog.swift i CalcUnits.swift, na podstawie TinyCast f99090889513c65ffba9477ef30abde61029a276. Autor i licencja jak powyżej; integracja z lokalnym kalkulatorem i własne testy regresji.

Adaptacje z 2026-10-12: sortowanie kopii aplikacji według wersji z TinyCast `4207ab11914470e79538fbffc6935f63b0bb3ad1` oraz skanowanie symlinków katalogów z `5ec0f9de11196183ea92f35c550c43395e2b2245` w SearchScopes.swift. Lokalne zmiany: odczyt świeżych metadanych w ApplicationProvider.swift, deterministyczne remisy, priorytet zakresów, ograniczenie głębokości i embedded apps, anulowanie oraz uzgadnianie personalizacji i celów skrótów w LauncherSearch.swift i LauncherController.swift. Autor i AGPL jak powyżej.

Fokus z 2026-10-12: zasada przywrócenia pola wyszukiwania po zamknięciu menu pochodzi z TinyCast `62abccdfc6cc06df7fc027099a4defe551386a88`, RootPaletteView.closeMenus. Własna implementacja w LauncherView.swift i LauncherController.swift używa lokalnego menu AppKit, sygnału zamknięcia popovera, tokenu prezentacji oraz ochrony kursora i IME. Nie przeniesiono infrastruktury paneli menu TinyCast.

Adaptacje kalkulatora z 2026-10-28: jednostka bez liczby po dzieleniu na podstawie Tinycast `1c3c2572e6`, konwersje w trakcie wyrażeń i w argumentach funkcji na podstawie `06f3bc75c7`. Źródła: https://github.com/abue-ammar/tinycast/commit/1c3c2572e6 oraz https://github.com/abue-ammar/tinycast/commit/06f3bc75c7. Copyright (C) 2026 Abue Ammar, AGPL-3.0-or-later; użyto na warunkach wersji 3. Zachowano lokalne obliczenia bez pobierania kursów i dodano testy regresji.

Inspiracja schowka z 2026-11-13: kolejność tekst, obraz, RTF, HTML oraz limit wejścia HTML na podstawie [Tinycast 7588828a3b](https://github.com/abue-ammar/tinycast/commit/7588828a3b4e3d128dd2de00b698f0c4a7ac590a). Copyright (C) 2026 Abue Ammar, AGPL-3.0-or-later, użyto na warunkach wersji 3. Własna konwersja HTML działa offline, a RTF ma także ograniczony rozmiar wejściowy. Dane trafiają do istniejącego szyfrowanego magazynu tekstu.

Dzielenie kwot: `CalcSplit.swift` zaadaptowano z `Tinycast/Features/Calculator/Model/CalcSplit.swift` w rewizji https://github.com/abue-ammar/tinycast/commit/2008ba93c114a594c20b5d72d3ffae8a2a26c0a6. Copyright (C) 2026 Abue Ammar, AGPL-3.0-or-later; użyto na warunkach wersji 3.

Ułamki i zaokrąglanie: `CalcTokenizer.swift` i `CalcRounding.swift` zaadaptowano z plików o tych samych nazwach w `Tinycast/Features/Calculator/Model/` w rewizji https://github.com/abue-ammar/tinycast/commit/6bf543fc6e2d7b4ef00726fcc4c492e471d116e6. Konwersje odwrotne: `CalcUnits.swift`, `CalcValue.swift` i `CalcExpressionParser.swift` zaadaptowano z odpowiednich plików w tym katalogu w rewizji https://github.com/abue-ammar/tinycast/commit/2008ba93c114a594c20b5d72d3ffae8a2a26c0a6. Copyright (C) 2026 Abue Ammar, AGPL-3.0-or-later; użyto na warunkach wersji 3.

Daty i strefy: `CalcDateTime.swift`, `CalcDateFacts.swift` oraz `CalcZoneSchedule.swift` zaadaptowano z plików o tych samych nazwach w `Tinycast/Features/Calculator/Model/` w rewizji https://github.com/abue-ammar/tinycast/commit/2008ba93c114a594c20b5d72d3ffae8a2a26c0a6. `CalcDateSpan.swift` zaadaptowano z `Tinycast/Features/Calculator/Model/CalcDateTime.swift` w rewizji https://github.com/abue-ammar/tinycast/commit/6bf543fc6e2d7b4ef00726fcc4c492e471d116e6. Copyright (C) 2026 Abue Ammar, AGPL-3.0-or-later; użyto na warunkach wersji 3.

Statystyka, język i finanse: `CalcLanguage.swift` na podstawie `Tinycast/Features/Calculator/Model/CalcQuestion.swift` i `CalcStatistics.swift`, `CalcMixedUnits.swift` oraz `CalcFinance.swift` z odpowiednich plików w tym katalogu, rewizja https://github.com/abue-ammar/tinycast/commit/6bf543fc6e2d7b4ef00726fcc4c492e471d116e6. Copyright (C) 2026 Abue Ammar, AGPL-3.0-or-later; użyto na warunkach wersji 3.

Ulepszenia z 2026-12-22:
- `exelban/stats`: cache portu hosta Mach w `MMHardware.c` (inspirowane `ef3146cfcc`), audyt obiektów IOKit/CoreFoundation/HID w `MMInput.c` (`d85c26351c`), obsługa klucza zasilania `PD0R` (DC In Rail Power) i agregacja najszybszego wentylatora `fastestFanRPM` (`69dd02d581`, `8dacd769b2`). MIT, Copyright (c) 2019 Serhiy Mytrovtsiy.
- `abue-ammar/tinycast`: skrócone temperatury `c`/`f` i symbol `º` w `CalcUnitCatalog.swift`/`CalcUnits.swift` (`ea30b30980`), pionowe wyrównanie tekstu w `NativeSearchField.swift` (`ef203b8b10`), ochrona celu przywracania schowka (`00839fca5e`), Quick Look w `LauncherQuickLookPolicy.swift`/`LauncherQuickLookController.swift` (`8ecfcffecd`, `d24fbaf0a3`), czyszczenie nieaktualnych wyników plików (`11f1a1df55`), rozpoznawanie 6-cyfrowych kolorów hex bez `#` w `ClipboardColorValue.swift` (`9b36e135d2`) oraz nazwy uprawnień macOS 26, 27.0–27.2 i 27.3+ w `PrivacyPermissionNaming.swift` (`3454879b42`). Copyright (C) 2026 Abue Ammar, AGPL-3.0-or-later; użyto na warunkach wersji 3.

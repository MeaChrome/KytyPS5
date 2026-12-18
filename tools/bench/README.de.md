# Benchmark- und PGO-Skripte

> **Ungetestet.** Diese Skripte wurden ohne Zugriff auf einen Windows-PC mit Spiel geschrieben. Geprüft ist nur, dass sie
> in PowerShell 7 fehlerfrei parsen, dass die Statistikfunktionen die erwarteten Werte liefern und dass `-DryRun` sauber
> durchläuft. Der erste echte Lauf sollte deshalb ein kurzer sein (siehe unten).

Beide Skripte sind dünne Hüllen um das, was das Repository schon hat (`tools/local/windows/bench-run.ps1`, `keys.ps1`,
`pgo-multi.ps1`, `tools/local/bench-windows.py`, `build-windows.cmd`). Es werden keine neuen Emulator-Schalter erfunden und
am Emulator oder an Standardwerten ändert sich nichts.

Voraussetzungen wie bei den vorhandenen Bench-Skripten: Windows PowerShell 5.1 oder neuer, Python im PATH, ein gebauter
Emulator, ein Bench-Spielstand (`_Build\bench-baselines\...` oder der Standard von `bench-windows.py`). Beim Benchmark
nichts anderes auf dem PC machen (kein Build, kein Training).

## 1. `bench-ab.ps1`: A/B-Benchmark ohne Schalter-Leck

**Das Problem:** `run-windows.ps1` setzt die `KYTY_*`-Schalter eines Starts in die Umgebung des aufrufenden
PowerShell-Prozesses und lässt sie dort stehen. Ein `-Set` aus Lauf 1 landete so in Lauf 2.

**Die Lösung:** Jeder Start läuft in einem eigenen, neuen PowerShell-Prozess. Dessen Umgebung wird vorher bereinigt:
*alle* `KYTY_*`-Variablen (aus der Sitzung, aus den Windows-Benutzer- und Systemvariablen) und `LLVM_PROFILE_FILE` werden
entfernt. Gesetzt werden nur `-Common` und die Schalter der jeweiligen Variante. Welche das waren, steht pro Variante in
`env-<Name>.txt` im Ergebnisordner.

Ablauf pro Start: Bench-Spielstand zurücksetzen, starten, bis zum HUD durchklicken, Laufweg (`-Plan`) gehen,
`-SettleSeconds` warten, dann `-Windows` Messfenster à `-Seconds` Sekunden. Die Starts wechseln sich ab: A B, B A, A B ...

```powershell
# Zwei Schalterstellungen, dieselbe exe, 4 Runden = 8 Starts
.\tools\bench\bench-ab.ps1 -SetB KYTY_MIMALLOC=1 -Rounds 4 -Label mimalloc

# Zwei Builds (z. B. PGO alt gegen neu), 120-Hz-Deckel
.\tools\bench\bench-ab.ps1 -ExeA _Build\ab\alt\kyty_emulator.exe -ExeB _Build\ab\pgo-20261219-1200\kyty_emulator.exe `
    -Vblank 120 -Label pgo

# Erst nur prüfen, was passieren würde (startet nichts)
.\tools\bench\bench-ab.ps1 -SetB KYTY_MIMALLOC=1 -DryRun
```

Wichtige Parameter:

| Parameter | Bedeutung |
|---|---|
| `-ExeA`, `-ExeB` | Emulator-Dateien (Standard: `_Build\windows\kyty_emulator.exe` für beide) |
| `-SetA`, `-SetB`, `-Common` | `KEY=WERT`, mehrere mit Komma (`A=1,B=2`). `KEY=` entfernt einen Schalter der Startkonfiguration, so wie bei `run-windows.ps1 -Set` |
| `-NameA`, `-NameB` | Anzeigenamen der Varianten |
| `-Rounds` | Runden; jede Runde startet A und B je einmal (Standard 4) |
| `-Windows`, `-Seconds` | Messfenster pro Start und ihre Länge (Standard 2 × 30 s) |
| `-Plan`, `-SettleSeconds` | Tastenfolge für `keys.ps1` (Standard: 10 s vorwärts) und Wartezeit danach |
| `-Baseline` | Ordnername in `_Build\bench-baselines` (sonst der Standard-Spielstand) |
| `-Vblank` | z. B. 120 für den 120-Hz-Deckel |
| `-StartupSeconds` | Zeitlimit bis zum HUD pro Versuch (Standard 240) |
| `-Delimiter` | CSV-Trenner; für deutsches Excel `-Delimiter ';'` |
| `-SkipPrepare` | Bench-Spielstand ist schon installiert (`bench-windows.py prepare`) und bleibt es |
| `-SkipSwitchCheck` | Schalternamen nicht gegen `src/` prüfen |

Der Schalternamen-Check sucht jeden `KYTY_...`-Namen per `git grep` in `src/`. Ein Tippfehler würde vom Emulator sonst
stillschweigend ignoriert. Bei zwei *verschiedenen* exe-Dateien kommt automatisch `KYTY_PREFETCH_CACHE=0` dazu (wie bei
`ab-exe.ps1`), sonst baut jede exe bei jedem Wechsel ihren Prefetch-Cache neu.

### Ergebnisse (`_Build\bench-ab\<Label>-<Zeit>\`)

* `summary.txt`: Tabelle pro Variante mit **Median** (ms und fps), **1 % Low** (fps), p99, **Max**, Anzahl Frames
  **über 50 ms** und über 100 ms, dazu die fps-Spanne der einzelnen Fenster und die Differenz B gegen A. Die Werte
  stammen aus allen Frames aller Fenster einer Variante zusammen. „1 % Low“ ist wie im Emulator (`LIVE_MEASURE`) der
  Mittelwert der schlechtesten 1 % der Frames, als fps.
* `runs.csv`: eine Zeile pro Messfenster (Start, Variante, Frames, fps, Median, 1 % Low, p99, Max, >50 ms, >100 ms, dazu die
  Werte des Emulators selbst `render_ms`, `emu_fps`, `emu_low1` zum Gegenprüfen). Fehlgeschlagene Starts stehen mit
  `status` drin und zählen nicht in die Tabelle.
* `frames-*.txt`: alle Frame-Zeiten (ms) eines Fensters, aus dem Live-Befehl `flips`.
* `launch-*.log`: Ausgabe des Starts (HUD-Erkennung), `env-A.txt` / `env-B.txt`: die tatsächlich gesetzten Schalter.

Grenzen: Der Emulator hält die letzten 8191 Frames. Bei mehr Frames pro Fenster (z. B. 240 fps × 40 s) steht in `status`
„truncated“; dann `-Seconds` kürzen. Die Skripte setzen den Bench-Spielstand zu Beginn ein (`bench-windows.py prepare`)
und stellen den eigenen Spielstand am Ende wieder her.

**Erster Testlauf:** `-Rounds 1 -Windows 1 -Seconds 10`, A und B identisch. Dann sollten beide Varianten fast gleich liegen
und `env-A.txt`/`env-B.txt` stimmen. Erst danach lange Läufe.

## 2. `pgo-cycle.ps1`: der PGO-Zyklus aus `tools/local/PGO.md`

Schritte (`-Stages`, Standard alle vier):

1. **Instrument:** instrumentierter Build (`-DKYTY_PGO_GENERATE=ON`, `-DKYTY_MARCH=x86-64-v3`) in `_Build\windows-pgogen`.
2. **Train:** `tools\local\windows\pgo-multi.ps1` fährt die Trainingsszenen und schreibt je ein `.profraw` nach
   `_Build\pgo\windows`. Das Training selbst (Prefetch-Wartezeit, Prüfung des Run-Logs, Spielstand sichern und
   zurückgeben) macht unverändert das vorhandene Skript.
3. **Merge:** `llvm-profdata merge` über die `.profraw` *dieses* Laufs, danach eine Plausibilitätsprüfung
   (`llvm-profdata show`, mindestens 100 Funktionen). Ergebnis: `_Build\pgo\windows\kyty-x86-64-v3-<Zeit>.profdata`.
4. **Build:** das Profil wird als `_Build\pgo\windows\kyty.profdata` installiert (das alte bleibt als
   `kyty-before-<Zeit>.profdata`), dann ein optimierter Build mit `-march=x86-64-v3` in **`_Build\windows-pgo`**
   (eigener Ordner; der normale Build und laufende Emulatoren bleiben unberührt, vorher wird sauber gecleant, weil
   Ninja bei gleichem Profilpfad sonst nichts neu baut). Die exe wird nach `_Build\ab\pgo-<Zeit>\` kopiert.

```powershell
.\tools\bench\pgo-cycle.ps1 -DryRun                     # zeigt Szenen und prüft die Spielstände, startet nichts
.\tools\bench\pgo-cycle.ps1                             # alles, dauert Stunden
.\tools\bench\pgo-cycle.ps1 -Stages Merge,Build -Raw a.profraw,b.profraw   # nur ab dem Zusammenführen
.\tools\bench\pgo-cycle.ps1 -Stages Build -Profile _Build\pgo\windows\kyty-xyz.profdata
```

* `-March`: Standard `x86-64-v3` (läuft auf allen CPUs mit AVX2). Für den eigenen PC `-March native`. Ein Build-Ordner
  behält sein `-march`: bei einem anderen Wert bricht das Skript ab, `-CleanGen` löscht den Ordner dann.
* `-Scenes`: Szenenliste für `pgo-multi.ps1` (Komma getrennt, `<Spielstand>[+KYTY_X=1]`). Standard: dessen fünf
  Standardszenen. Die Spielstände müssen unter `_Build\bench-baselines\<Name>\PPSA01341` liegen; fehlende überspringt
  `pgo-multi.ps1`, das Skript warnt vorher.
* `-LlvmProfdata`: Pfad, falls `llvm-profdata.exe` nicht in `C:\Program Files\LLVM\bin` liegt (LLVM-Version wie beim Build,
  19.1.7).
* Protokolle: `_Build\pgo-cycle\<Zeit>\` (Build-Logs, `train.log`).

Das Skript ändert **nicht** das eingecheckte `tools\pgo\kyty.profdata`. Soll ein neues Profil ins Repository, kopiert man es
selbst und committet es. Vergleich alt gegen neu mit `bench-ab.ps1 -ExeA ... -ExeB _Build\ab\pgo-<Zeit>\kyty_emulator.exe`.
Nach `PGO.md` nicht nebenher messen oder bauen, und Trainings- und Benchmark-Szenen nicht mit dem Vergleich vermischen.

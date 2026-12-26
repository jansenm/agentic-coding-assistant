<!--
SPDX-FileCopyrightText: 2026 Michael Jansen <ferroclass@michael-jansen.biz>

SPDX-License-Identifier: MPL-2.0
-->

# TODO — der aktive Backlog (Features)

Stand: 2026-12-26, Branch `feature/workspace-integration`. Diese Datei ist der
**kurzfristige Feature-Backlog**: was als Nächstes gebaut oder entschieden
werden will. Der große Plan steht in `ROADMAP.md` (Phasen, Produktthese,
„Later“-Ideen, Ground Rules), **Entscheidungen** in den ADRs
(`docs/source/decisions/`).

**Erledigtes fällt hier raus.** Die Commits und die ADRs sind der Record —
es gibt bewusst keine „Erledigt“-Chronik mehr. Review-Befunde und
Harness-Feedback sind **Issues im GitHub-Projekt** (ein Issue je Befund, die
Nummer im Titel ist die ID, Konvention in `review-process.md`); sie gehören
nicht in diese Datei.

Die früheren Nummernkreise **T1–T15** („offen gegen opencode“) und **B1–B7**
(Dogfooding-Blocker) sind geschlossen und werden **nicht neu vergeben**. ADRs,
die „T4“/„B3“/„B7“ zitieren, meinen diese historische Liste; die Herkunft
steht im jeweiligen ADR. Offen aus diesen Listen sind nur noch die unten
stehenden Punkte, jetzt ohne Nummer.

Die Runde-1–5-Notizen der Ratatui-Ära (`Styles`, `Palette`, `Composer`,
`LiveBand`, `CellSession`, `TuiCase`, `TranscriptView`, `ui/tui.ex`) sind
**gelöscht, nicht umgeschrieben**: diese Module existieren nicht mehr. Wo ein
Punkt inhaltlich weiterlebt, steht er hier mit seinem heutigen Ort; alles
andere ist mit dem Breeze-Umzug (ADR 056) gegenstandslos geworden.

## Offene Aufgaben (Owner)

* **Ask-Dialog: ALT/Shift+Enter im Freitext.** Im Frage-Dialog („type your
  own“) sind ALT+Enter/Shift+Enter laut Keymap `:insert_newline`; der Wizard
  routet aber nur Enter/Escape/Backspace/Pfeile und druckbare Zeichen
  (`question_input/2`) — die Kombination fällt in den `nil`-Zweig und wird
  **verworfen**, ohne den Custom-Puffer anzufassen. Der Owner-Report („löscht
  was ich geschrieben habe“) ist damit noch nicht erklärt: entweder kommt der
  Verlust aus dem Fallback in `composer_fallback_input/3`, oder aus dem
  Verhalten von Breeze beim Fokuswechsel. Reproduzieren, dann entscheiden:
  Newline einfügen (mehrzeiliger Freitext) oder Kombination ignorieren, ohne
  den Puffer anzufassen.
* **Teil-Repo (`workdir`):** geplant, aber noch nicht gebaut — der Sandbox-Root
  bleibt das aktuelle Verzeichnis (Kontext), ein **explizit konfiguriertes**
  Unterverzeichnis (`[scope] workdir` in `config.toml`) soll die Schreibgrenze
  sein (nur Schreiben scope-beschränkt, Lesen bleibt scope-weit), mit klarer
  Fehlermeldung außerhalb. Undo/Checkpoint bekommt damit seinen Umfang;
  Alternative „eigenes Shadow-`.git` statt Nutzer-Repo“ besprochen,
  zurückgestellt.
* **Projekt-`ui.toml`-Pfad ist tot.** `Keymap.load/0` liest nur global
  (`UserConfig.load_safe(nil)`); ein Projekt-`ui.toml` wird nicht gelesen.
  Entweder verdrahten oder den Pfad entfernen. Dazu: `Prompt.git_repo?/1`
  prüft nur `.git` im Scope-Root, nicht in den Sandbox-Roots eines
  Multi-Sandbox-Workspace.
* **Pro-Modell-Fenstertabelle?** Die Auflösung ist heute Key plus Katalog;
  offen ist, ob eine `[context_windows]`-Tabelle gewünscht ist (ADR 037).
* **Borrowed Members: behalten oder entfernen?** Der aktuelle Usecase ist
  unklar; Gitspace `borrowed` ist ein symlink auf einen externen Checkout
  (nicht von Gitspace verwaltet), der Coding Agent macht ihn deshalb
  read-only. Denkbarer Usecase: einen externen Checkout (z. B. einen
  Redesign-Branch) read-only als Kontext in einen anderen Workspace
  einbinden, ohne einen eigenen Worktree/Branch anzulegen. Wenn sich dafür
  kein echter Bedarf zeigt, später vollständig entfernen (Gitspace
  `--borrow`/Ownership/Teardown-Unlink + Coding-Agent-Read-only-Sonderfall/
  Sidebar-Badge), statt einen dritten Ownership-Modus daraus zu machen.
* **Arg-Editing im Approval-Dialog.** `decide_pending(term, :edit)` schreibt
  heute nur „arg editing is not migrated to Breeze yet — use n to reject“.
  Vor dem Breeze-Umzug war `e` als „soon“ reserviert; jetzt ist es eine
  sichtbare Sackgasse. Entweder bauen oder die Taste aus dem Dialog nehmen.

## Zuerst: Live-Smoke

* **`compact`-Tool: nutzt der Agent es, und wann?** Das Tool ist da (ADR 040
  OQ1), aber noch **nicht live beobachtet**. Der nächste lange Lauf zeigt:
  (a) findet das Modell den Hebel (der Budget-Block nennt ihn), und (b) zieht
  es ihn am richtigen Punkt — **viel Rauschen rein, wenig Ergebnis raus**,
  nach einem erledigten, suchlastigen Schritt, *nachdem* der Ertrag in
  `notes` steht — statt zu früh oder statt `notes`. **Entschieden
  (2026-09-30): erst messen, dann genau eine Nachschärfung**, wenn nötig in
  der **Tool-Beschreibung** (der Ort, an dem die Entscheidung fällt). *Keine*
  Fahrplan-Semantik („nach jedem Todo compacten“) — jeder Compact blockiert
  Minuten Provider-Zeit und wirft Detail weg. Verworfene größere Option
  (nicht jetzt): ein dynamisches Rausch-Signal im Budget-Block.
* **Frage-Dialog doppelt gestellt?** Der Race-Fix (ADR 027 Amendment) muss
  live bestätigt werden: der Dialog darf nach der Antwort bleiben, wenn der
  Agent nachfragt; der zweite identische Ask sollte ausbleiben. Nur mit
  echtem Provider prüfbar.
* **esc stoppt ein laufendes Kind.** Die TUI ruft `Session.interrupt/1` für
  jedes aktive Kind (ADR 018 Amendment (ii)). Mid-tool hard cancel ist
  erledigt (ADR 043): ein hängender `shell`/`grep` endet binnen 250 ms. Live
  noch zu bestätigen: der Doppeldruck beendet einen hängenden `shell`
  wirklich, und der Parent bekommt `STOPPED by the user` statt eines
  Timeouts.
* **ADR 030 live.** Der Umbau ist test-verifiziert, aber der bwrap-Datei-Pfad
  lief nur in den Integrationstests: live prüfen, dass
  `read_file`/`write_file`/`edit`/`list_dir` unter echtem bwrap sauber
  arbeiten (inkl. `hide`/`ro`), der Session-Start auf einem Host ohne bwrap
  verständlich verweigert, und `shell`/`git` ohne Rückfrage laufen.
* **hide für Dateien mit `--dev-bind`** wurde live gefunden und gefixt
  (Nodev-EACCES); ein Live-Lauf über die Mount-Konfiguration bestätigt es.
* **Breeze-Terminal-Gates** (ADR 056, Task #107): Paste, Resize, Wide-Chars,
  Scrollback/OSC 133 in echten Terminals — die Testläufe benutzen weiter
  einen Fake-Adapter.

## Offen gegen opencode

| Punkt | Stand |
| --- | --- |
| `websearch` neben `webfetch` | offen (Such-API-Abhängigkeit; `webfetch` ist da) |
| `patch_file` (mehrere exakte Ersetzungen in einem Call, **atomar**) | offen — es gibt nur `move_region` (eine Region, zwei Dateien, ADR 045) und `edit` (ein exakter Treffer). Offen bleibt der atomare Mehrfach-Edit und, danach, eine Fuzzy-Match-Kette plus LSP-Diagnostik nach dem Edit |
| `copy_file` / Kopieren | zurückgestellt — bisher nie gebraucht (nur rename). Wenn doch: evtl. `rsync` statt `cp`; `rsync` ist aber nicht POSIX-garantiert, `cp` schon (ADR 045, Non-Goal) |

## Session-Storage (ADR 020)

Die Engine ist umgestellt (ADR 020 R16 + ADR 023). Offen:

* **Import** existiert bewusst nicht: `binary_to_term` ohne `[:safe]` ist für
  lokale Eigentümer-Dateien ok, ein Fremd-Import bräuchte erst Safe-Decoding
  (ADR 020, Export). Nur anfassen, wenn Import gewollt ist.
* Offene Fragen R-Nummern siehe ADR 020 selbst.

## Struktur: `breeze_tui.ex`

`lib/coding_agent/ui/breeze_tui.ex` ist mit **9070 Zeilen, 618 `defp` und 69
`handle_info`-Klauseln** die größte Datei im Baum (zuvor `ui/tui.ex`, 4803
Zeilen — die Aufteilung in `Sidebar`/`Display`/`Tabs`/`Stats` ist mit dem
Breeze-Umzug wieder zusammengelaufen). Der interne Aufbau ist nur durch 12
`# --`-Kommentare getrennt. Kandidaten in der Reihenfolge, in der sie sich
abtrennen lassen:

* **Die Session-Events** (`handle_info({:agent, …})`-Familie) in ein Modul mit
  dem View-State als Eingabe/Ausgabe — sie sind der Grund, warum die Datei
  überhaupt so groß ist. Ein Schnitt hier macht `handle_info` prüfbar, ohne
  einen Terminal zu starten.
* **Der Mount-State** ist ein 93-Feld-`assigns`-Literal an einer Stelle
  (`mount/2`, Zeilen 63–207), gelesen über 113 `Map.get(assigns, …)`. Siehe
  „Maps → Structs“.
* **Die Overlay-Renderer** (`overlay_lines/1` und die `*_overlay`-Familien)
  sind reine Formatierung wie `Sidebar`/`Dialog` und brauchen keinen
  View-State-Zugriff außer `assigns`.
* **`test_mode?`-Branches** (44 Vorkommen: 43 hier, 1 in `stats.ex`) durch
  injizierte Behaviours ersetzen, wo sie schon Bugs durchgelassen haben. Der
  Timer-Block ist der Präzedenzfall: `arm_timer/5` fragt `test_mode?/1` jetzt
  an **einer** Stelle statt in jedem Helfer.
* **Glyph-Pässe** (kosmetisch, nur breitensichere geometrische Glyphen):
  Info-/Warn-/Fehlerzeilen tragen `✖` als eingebackenen String an 6 Stellen
  statt eines rollen-gewählten Leitglyphs.

## Maps → Structs

**Regel (Owner-Entscheidung 2026-11-01):** ein Record, dessen Keys zur
Compile-Zeit feststehen, ist eine **Struct**, keine Map. Maps bleiben nur
**Wörterbücher** (Keys nicht vorher bekannt). Die Regel steht in `AGENTS.md`
(„Maps become structs when the shape is known"); hier steht, **was noch offen
ist**.

Zählung auf `feature/workspace-integration @ 73d9e53`:
`grep -rl defstruct lib/ | wc -l` → **22 Module**, und
`grep -rn '@type [A-Za-z_]* :: %{' lib/ | wc -l` → **41 Map-Shapes**. Davon
sind **4 Wörterbücher** (`Permissions.entries`, `Permissions.layer`,
`Question.question`, `Keymap.t` — Keys nicht vorher bekannt), also **37
Records**, die eine Struct sein sollten. (Die alte Zählung „17 / 26“ war die
der Ratatui-Ära.)

### 1. Der View-State — die größte Lücke

`BreezeTui` hat **kein** `defstruct`: der State ist ein 93-Feld-Literal in
`mount/2`. Der Preis ist derselbe wie damals bei `ui/tui.ex`, nur größer
geworden: 113 `Map.get(assigns, …)`-Lesezugriffe, davon ein Teil mit Default,
sind die Stellen, an denen der Code *nicht weiß*, ob ein Feld existiert — in
einer Struct wäre die Antwort „ja, und zwar mit genau diesem Wert“. Ein Feld,
das nur der Aufrufer kennt, kann heute unbemerkt dazukommen.

Ein `%BreezeTui.State{}` ist kein Umbenennen, sondern eine **Inventur**: 93
Felder wollen in Gruppen (Sitzung / Eingabe / Transkript / Tabs / Overlays /
Dialoge), und die 12 `# --`-Abschnitte sind der erste Entwurf dafür. Das ist
der nächste große Schnitt. **Achtung:** der State kreuzt keine
Persistenzgrenze (er lebt nur im View-Prozess), also ist hier kein
`from_map/1` nötig.

### 2. Die Records mit den meisten Aufrufstellen

| Ort | Form | Warum es sich lohnt |
| --- | --- | --- |
| `Core.Tools.scope` | 13-Feld-Map (`required(:root)`) | `%{root: …}` steht in 6 Tool-Dateien; `Tools.in_scope?/2`, `FileExec` und `Sandbox` lesen ihn unterschiedlich. Eine `Scope`-Struct mit `new/1` macht die optionalen Felder (`mounts`, `sandbox_id`, `ownership`, `role`, `policy`, …) zu benannten Feldern statt zu `Map.get`-Raten. **Größter Einzelgewinn.** |
| `Core.Sandbox.profile` | `required`/`optional`-Map | Produzent (`Sandbox`) und Verbraucher (`Bwrap`, `Spill`, `Shell`) sind getrennte Module; ein Tippfehler im Grant-Namen fällt heute nur als „Grant fehlt“ auf — also als stiller Rechteverlust (ADR 015: „must refuse, never silently widen“). |
| `UI.Commands.t` | 7-Feld-Record | Der Typ ist deklariert und wird an jeder Palette-Stelle als Map gebaut; ein Struct macht Tippfehler im Feldnamen zum Compile-Fehler. |
| `UI.Menu.t` / `UI.Menu.item` | deklariert, **0 Referenzen** | Die einzige Stelle, die den Typ nennt, ist der Typ selbst; `menu_popup/1` baut eine Map daneben. Entweder Struct oder Typ löschen. |
| `Core.Costs.balance` **und** `Core.Session.Usage.balance` | **zwei** zeichengleiche 5-Feld-Shapes | Der Produzent (`Costs`) und der Speicher (`%Usage{balance:}`) definieren denselben Typ doppelt. Eine Struct (`Costs.Balance`) löscht die Kopie. |
| `Core.Session.Export.data` | 7-Feld-Record | Wird nach JSON gerendert; die Feldnamen sind Vertrag. Struct + `Jason.Encoder`-Ableitung wäre **eine** Wahrheit statt String-Keys im Renderer. |
| `Core.Sandbox.Mounts.t` | 3 Listen | Schon ein Record, nur ohne Struct — `%Mounts{}` wäre ein Ein-Zeilen-Umbau. |
| `Core.Interrupt.snapshot` | 3-Feld-Record | Nur Diagnose/Test, aber der einzige Weg, den Interrupt-Zustand zu lesen. |

### 3. Die kleinen Records (mechanisch, ein Record pro Commit)

`Core.Region.result` (6 Felder, wird von `MoveRegion` in Fehlermeldungen
zerlegt), `Core.Session.Gate.plan` (5 Buckets), `Core.Session.Timing.round`
(`%{round, llm_ms, tool_ms}` — der Typ existiert, `Timing.last` speichert ihn
aber als Map), `Core.Checkpoint.t`, `Core.Spill.writer` (10 Felder,
`File.io_device()` darin), `Core.Session.Subagent.result`,
`Core.Providers.Discovery.model_entry`,
`Core.Providers.Catalog.Refresh.report`, `UI.Keymap.event` und
`UI.Keymap.pattern` (je 2 Felder — der Tastendruck-Pfad, also der heißeste;
ein Struct ist hier vertretbar, aber nicht wichtig).

### 4. Was **Map bleiben soll** (Wörterbuch oder Fremdform)

* `Permissions.entries` / `Permissions.layer` (`tool => pattern => decision`)
  — Keys kommen aus der Policy-Datei.
* `UI.Keymap.t` (`action => [pattern]`) — Nachschlagetabelle.
* `Core.Session.Question.question` (`%{String.t() => …}`) — **die Form
  diktiert das Modell** (die Keys sind die Felder des `ask`-Arguments). Eine
  Struct erst am Rand, wo wir sie lesen (`question_input/2`,
  `overlay_lines/1`), nicht als Speicherform.
* `Usage.marker` (`map() | nil`) — was der Provider zurückgibt.
* `todos` und die Tool-Argumente — wie `question`, JSON des Modells. Eine
  Struct erst am Rand (`Prompt.fit_todos/1` liest heute
  `todo["content"] || todo[:content]`), nicht als Speicherform.
* `ReqLLM`-Strukturen (`pending_round_calls`/`_results`, `Context`) — fremde
  Module.

### 5. Der Rand, an dem ein Struct-Upgrade passiert

`Core.Session.State` wird als `term_to_binary` persistiert. Ein Feld, das von
Map zu Struct wechselt, braucht `new/0` + `from_map/1` **an der Ladestelle**
(`State.from_map/1`, wie `Usage.from_map/1` es vormacht) — nie eine Migration
mitten im Code, und nie ein `Map.get` als Krücke an den Aufrufstellen.

## UI — offen

Die Runden 1–5 der Ratatui-Ära sind mit dem Breeze-Umzug gegenstandslos; was
inhaltlich weiterlebt, steht hier an seinem heutigen Ort
(`Breeze.Sidebar`, `Breeze.Transcript`, `Breeze.Dialog`).

* **Air pro Eintrag differenzieren.** `Transcript.layout_entry/2` hängt an
  jeden Eintrag genau **eine** Leerzeile (`padding-bottom-1` der Breeze-Box).
  Vorschlag unverändert: tool 1 / info 1 / reasoning 2 / assistant 3. Achtung:
  die Höhe ist Teil der Messung (`height/2`), also nur gemeinsam mit dem
  Renderer ändern.
* **Sidebar-Werte rechtsbündig.** `Sidebar.row_lines/3` füllt den Wert links
  auf (`String.pad_trailing(label, @label_width) <> " " <> value`); die
  Punktausrichtung der Ratatui-Zeit ist damit weg, nicht ersetzt.
* **Sidebar entdoppeln.** `model`, `provider` und `effort` stehen als eigene
  Zeilen im Panel, obwohl das Modell beim Turn ohnehin im Header/Signatur
  steht. Vor dem Breeze-Umzug war das Band die zweite Quelle; heute ist die
  Frage nur noch „braucht die Sidebar diese drei Zeilen?“.
* **Overlay-Höhe.** Alle Overlays bekommen jetzt eine `overlay_body_height`
  und eine `.scroll`-Region, aber nur `:text_overlay` **schneidet** die Zeilen
  auf diese Höhe (`Enum.slice/3`); `budget`/`doom`/`question`/`approval`
  überlassen das Scrollen der Breeze-Komponente. Das ist konsistent, solange
  die Komponente wirklich clippt — prüfen, sobald ein Overlay höher wird, als
  das Panel ist.
* **Markdown-Politur.** Erledigt ist: Heading-`#` wird in
  `Transcript.render_markdown/3` entfernt (die Padding-Länge bleibt erhalten),
  und Reasoning-Spans werden gedämpft. Offen bleibt die Farbgebung von
  Inline-Code und Fences — sie kommt heute vollständig aus `Breeze.Markdown`
  und ist damit keine Coding-Agent-Entscheidung mehr.

## TUI-Wunschliste (ROADMAP „Later“, Nutzerliste)

* **Navigator** (ctrl-g: Go To Questions / Blocks) — vom Owner als
  wertvollstes Stück bezeichnet. Der frühere Anker `block_at_row/2` ist mit
  `ui/tui.ex` verschwunden; die Aufgabe beginnt also mit der Frage, wie im
  Breeze-Transcript überhaupt eine Zeile→Eintrag-Zuordnung entsteht
  (`Transcript.viewport/4` liefert `{entry, top, height}` — das ist der
  Anknüpfungspunkt).
* **Frame-Scrolling-Artefakte** — der Owner fixt selbst, kein Stopper.
* **TUI: volle Breite.** Der frühere „reading measure“ (`@measure 100` in
  `ui/tui.ex`, `content_width/1 min(w, @measure)`) ist mit der Datei
  verschwunden: die Breiten kommen heute aus `Sidebar.layout_widths/2` und
  deckeln nichts. Nur noch offen, ob der Owner damit zufrieden ist.

## UI-Leitplanken (bleiben; Heimatorte statt Alt-Doc)

* Keine Farbe an der Aufrufstelle — Klassen kommen aus `Breeze.Dialog`
  (`span/2`, `footer_lines/2`) und `Breeze.Sidebar`; ein View, der
  `"text-warning"` von Hand setzt, ist ein Befund. Heute gibt es 69
  Klass-Literale in `lib/coding_agent/ui/` (`text-muted` 64×,
  `text-primary` 59×, `text-accent` 31×) — der Vorrat ist der Beleg, dass die
  Regel noch nicht überall gilt.
* `measure = paint`: Höhen-Rechnungen nur gemeinsam mit dem Renderer ändern
  (ADR 028). `Transcript.layout_entry/2` ist der Ort, an dem beides
  zusammenkommt.
* Der Transcript-Hintergrund bleibt die Terminal-Vorgabe; nur App-Flächen
  sind gefüllt (`bg-panel`).
* Farb-Asserts nur über den Test-Adapter, der die Zellen liest
  (`Breeze.Test`), nicht über gerenderte Strings.
* Was eigene Daten **und** eigene Funktionen hat, wird ein eigenes Modul
  (Owner-Entscheidung; `Breeze.KeyEvent` und `Breeze.Dialog` sind die
  jüngsten Präzedenzfälle).

## Doku-Staleness

* **ADR 028** nennt `TranscriptView.viewport/5`, `TranscriptView.total_height/3`
  und `Tui.transcript_widgets/2` — keines dieser Module existiert. Heute ist
  es `Breeze.Transcript.viewport/4`, `total_height/3` (nur noch Test-Primitiv)
  und `layout_entry/2`. Der ADR-Text ist die Begründung, nicht die
  Ortsangabe — die Modulnamen müssen aber stimmen.
* **ADR 007** bleibt bewusst `Proposed`: die Spezialisten-Matrix ist ungebaut
  (ROADMAP „6c“), der Record ist ein Plan, keine Entscheidung.
* **ADR 035** (`ex-ratatui`-Source-Build) ist `Superseded by ADR 056` und
  bleibt als Record stehen.

## Offene ADR-Fragen

Nicht duplizieren — sie stehen in den ADRs selbst: 025 q3, 026 q1–3,
027 q1–3, 028 q1–3, 029 q1–3, 024 q2–3, 020 q2, 022, 018 (Tab-Design in
Amendment (ii) beantwortet; offen nur die Keys/Cap-Config), 007 (Proposed:
Spezialisten-Matrix, Produktthese, ungebaut).

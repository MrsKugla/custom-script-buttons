# Script Buttons

Plugin per [Tern](https://docs.stencil.so/tern/) su Windows: un blocco con bottoni colorati,
ognuno collegato a uno script locale. Un clic lancia lo script, e l'output compare
nel blocco sotto i bottoni, con l'esito alla fine. Se lo script chiede qualcosa,
rispondi da un campo di input.

![I bottoni del blocco](docs/overview.png)

## Funzioni

- **Bottoni colorati**: etichetta, script e colore hex a scelta (sfondo
  trasparente, bordo pieno). Ci sono 8 colori pronti, oppure il selettore colori
  di Windows.
- **Note**: un testo libero per bottone, per esempio quando va lanciato lo
  script. Si vede passando sopra il bottone; i bottoni con una nota hanno una
  piccola icona ≡ in basso a destra.
- **Parametri di avvio**: testo aggiunto dopo lo script (`-AgentVersion 1.2.64`).
  Un segnaposto `{?Versione}` chiede il valore a ogni lancio, proponendo
  l'ultimo usato.
- **Spostamento dei bottoni**: clic sul pallino di un bottone per prenderlo, poi
  clic dove metterlo; passando sopra gli altri bottoni una barra mostra dove
  andrà.
- **Output nel blocco**: ogni lancio ha il suo riquadro richiudibile, con lo
  spinner, il tempo trascorso e l'output riga per riga. Alla fine compare l'esito
  (Completato, Errore con il codice di uscita, Fermato) con la durata.
- **Più script insieme**: i riquadri formano una lista sotto i bottoni, il più
  recente in alto. Rilanciare uno script già attivo chiede conferma.
- **Input**: ogni riquadro ha un campo che manda una riga allo script a ogni
  Invio, per `Read-Host`, `input()` e `set /p`.
- **Selettori di Windows** per scegliere lo script, il colore e la cartella della
  configurazione.

## Requisiti

- Windows 10/11 con Windows PowerShell 5.1 (già presente in Windows).
- Tern con i plugin attivi. Testato con Tern 0.9.18.
- `git` nel `PATH`, per installare da GitHub.
- Python nel `PATH`, solo per lanciare script `.py`.

## Installazione

In un pane di Tern:

```powershell
tern plugin install github.com/MrsKugla/custom-script-buttons
```

Tern copia il
plugin nella sua cartella dei plugin (`tern plugin dir` la mostra) e lo carica
subito. Per controllare che sia stato caricato:

```powershell
tern plugin list
```

Nell'elenco deve comparire `custom-script-buttons … ready`.

Per installare da una cartella locale, per esempio un clone del repository:

```powershell
tern plugin install C:\percorso\custom-script-buttons
```

## Aggiornamento

Tern non ha un comando di aggiornamento: per aggiornare si reinstalla con
`--force`, che sostituisce la copia installata:

```powershell
tern plugin install github.com/MrsKugla/custom-script-buttons --force
```

Il plugin si ricarica da solo. Restano invariati i bottoni (stanno nei file
`script-buttons.json` delle tue cartelle) e la cartella di ogni blocco aperto.
Uno script in esecuzione durante l'aggiornamento continua a girare, ma il blocco
ne perde l'esito e mostra "Interrotto (plugin ricaricato)".

`tern plugin list` mostra la versione installata.

## Disinstallazione

```powershell
tern plugin remove custom-script-buttons
```

Le configurazioni `script-buttons.json` nelle tue cartelle restano dove sono.

## Uso

### Aprire il blocco

Dalla palette dei comandi (Ctrl+Shift+P) scegli **New Script Buttons block**. Il
blocco usa la cartella del pane da cui lo apri e ci crea `script-buttons.json`.
Se quella cartella non si trova, il blocco chiede per prima cosa dove salvare la
configurazione. Il pulsante 📁 in alto cambia cartella.

Più blocchi aperti sulla stessa cartella condividono gli stessi bottoni.

### Aggiungere e modificare un bottone

**+ Nuovo** apre il form. Per modificare un bottone usa il tasto destro →
**Modifica…**.

![Il form di un bottone](docs/form.png)

| Campo | Note |
| --- | --- |
| Etichetta | Il testo sul bottone |
| Script | Percorso del file; **Sfoglia…** apre il selettore file di Windows |
| Parametri | Facoltativi; aggiunti dopo lo script, vedi [Parametri di avvio](#parametri-di-avvio) |
| Note | Facoltative; Maiusc+Invio per andare a capo |
| Colore | Uno degli 8 colori pronti, un hex (`#22c55e`) o **Scegli…** per il selettore colori |

Tab passa da un campo all'altro, Invio salva, Esc annulla.

Le note si vedono passando sopra il bottone:

![Tooltip con la nota](docs/tooltip.png)

### Riordinare, spostare, eliminare

Clic sul pallino in alto a destra di un bottone: il pallino diventa rosso, il
bottone tratteggiato e il cursore diventa quello di spostamento. Passando sopra
un altro bottone compare una barra sul lato dove andrà: metà sinistra = prima,
metà destra = dopo. Un clic lo mette lì, gli altri scalano. Un nuovo clic sullo
stesso pallino o Esc annullano; il pallino di un altro bottone prende quello.

![Spostamento di un bottone](docs/move.gif)

Il tasto destro su un bottone offre anche **Sposta indietro**, **Sposta avanti** ed
**Elimina** (con conferma; lo script resta sul disco).

![Menu del tasto destro](docs/menu.png)

### Lanciare uno script

Un clic sul bottone lancia lo script nella sua cartella, in un nuovo riquadro in
cima alla lista sotto i bottoni. Più script possono girare insieme, ognuno nel suo
riquadro; **Ferma** termina lo script e i processi che ha avviato.

Se lo script di quel bottone è già in esecuzione, un avviso chiede conferma:
**Lancia un'altra copia** (Invio) ne avvia una seconda accanto alla prima,
**Annulla** (Esc) lascia stare. Dipende dallo script se due copie possono girare
insieme (stessa porta, stessi file).

Un clic sulla testata di un riquadro lo chiude o lo riapre; chiuso, mostra solo
nome ed esito. **Pulisci finiti**, sopra la lista, toglie tutti i riquadri
conclusi. Il blocco tiene al massimo 12 riquadri: oltre, spariscono i più vecchi
tra quelli finiti.

![Script in esecuzione](docs/running.png)

Se lo script chiede un input, scrivi la risposta nel campo `›` e premi Invio. La
riga inviata compare nell'output in azzurro:

![Input inviato a uno script](docs/input.png)

Alla fine compaiono l'esito e la durata; l'output degli errori (stderr) è in
rosso. **Rilancia** ripete lo script con gli stessi parametri, **Pulisci** chiude
il riquadro.

![Script terminato con errore](docs/error.png)

### Parametri di avvio

Il campo **Parametri** del form contiene il testo da aggiungere dopo lo script,
come lo scriveresti in console:

```text
-AgentVersion 1.2.64 -Destinazione "C:\Cartella con spazi"
```

Gli spazi separano i parametri; le virgolette doppie tengono insieme un valore
con spazi.

Per un valore che cambia a ogni lancio, scrivi un segnaposto `{?Nome}`:

```text
-AgentVersion {?Versione}
```

Al clic sul bottone si apre una richiesta con un campo per ogni segnaposto,
precompilato con l'ultimo valore usato. Sotto i campi c'è l'anteprima del
comando. Invio lancia, Esc annulla, Tab passa al campo successivo. Il valore di
un segnaposto resta un unico parametro anche se contiene spazi.

Il comando lanciato compare sopra l'output, e il tooltip del bottone mostra i
parametri.

### Widget nella barra in basso

Il plugin offre anche il widget **Script Buttons** per la barra dei widget in
fondo alla finestra. Si aggiunge una volta: palette › **Edit widgets…**.

- Passando sopra il widget (o cliccandolo) si apre la scheda. In cima c'è
  **Apri blocco**, che apre il blocco come riquadro mobile nella tab attiva (e
  diventa **Chiudi blocco** finché resta aperto lì), con accanto **▴/▾** per
  compattare o espandere la scheda; sotto c'è la cartella con **Cambia**.
- Nella scheda estesa ogni bottone compare con il suo colore, come nel blocco:
  un clic in qualsiasi punto lo lancia. Se Tern cambia il proprio stile
  interno, i bottoni tornano righe semplici con **Avvia**.
- La scheda compatta mostra solo **Apri blocco**, **▾** e la cartella. La
  scelta resta salvata.
- I segnaposti `{?Nome}` e l'**Input** si chiedono in un campo sopra il pane,
  con l'ultimo valore usato già scritto. Un bottone già in esecuzione chiede
  conferma prima di avviarne un'altra copia.
- Ogni lancio ha un riquadro del colore del suo stato, con **Input** e
  **Ferma**, poi **Rilancia** e **Pulisci**, e **▾/▴** per aprire o chiudere
  sotto di sé le sue ultime 40 righe di output, a capo. Un lancio nuovo si apre
  da solo; un solo output aperto alla volta. Oltre il 60% della finestra la
  scheda scorre. Nella barra compaiono nome e tempo dell'ultimo lancio.
- Ogni sessione vede solo i lanci partiti da lì: quelli delle altre continuano
  a girare e ricompaiono tornando nella loro sessione.
- I bottoni si aggiungono, modificano e riordinano solo dal blocco (anche con
  il comando «Script Buttons: apri o chiudi il blocco mobile»).
- Ogni sessione ha la sua cartella. All'inizio è quella del pane attivo, e
  viene ricordata appena contiene `script-buttons.json`; **Cambia** la sceglie.
  Rinominando la sessione la scelta si perde.
- Gli script lanciati dal widget appartengono alla finestra: chiudendola o
  ricaricando il plugin, il widget non ne mostra più l'output.

## Tipi di script

| Estensione | Lanciato con |
| --- | --- |
| `.ps1` | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File` |
| `.bat`, `.cmd` | `cmd.exe /d /s /c` |
| `.py`, `.pyw` | `python -u` (UTF-8) |
| `.exe`, `.com` | direttamente |
| `.vbs`, `.vbe`, `.js`, `.jse`, `.wsf` | `cscript.exe //nologo` |
| altre | `cmd.exe /d /s /c` (associazione del file) |

## Limiti

- L'input è una riga alla volta, inviata con Invio. I programmi che leggono un
  tasto singolo (`pause`, `choice`) non ricevono niente.
- Quello che scrivi nel campo di input è visibile in chiaro, password comprese.
- Gli script girano senza finestra: programmi con interfaccia grafica possono
  aprire comunque le loro finestre, ma l'output in console non arriva.
- L'output mostrato è limitato agli ultimi 256 KB per riquadro; dopo un riavvio
  di Tern il blocco conserva gli ultimi 8 riquadri, con gli ultimi 16 KB di
  output ciascuno. Uno script ancora in esecuzione torna come "Interrotto".
- Un riquadro chiuso non aggiorna l'output finché non lo riapri: così molti
  script attivi insieme non rallentano il blocco.

## Dove sono i dati

| Cosa | Dove |
| --- | --- |
| Bottoni (etichetta, percorso, colore, note) | `script-buttons.json` nella cartella scelta per il blocco |
| Output e input dell'ultimo lancio | `%LOCALAPPDATA%\Tern\plugin-data\custom-script-buttons\` (sostituiti al lancio successivo dallo stesso blocco) |
| Cartella del widget per ogni sessione | `kv.json` in `%LOCALAPPDATA%\Tern\plugin-data\custom-script-buttons\` |

Formato di `script-buttons.json`:

```json
{
  "version": 1,
  "buttons": [
    {
      "id": "b1",
      "label": "Backup NAS",
      "path": "C:\\scripts\\backup.ps1",
      "color": "#7c6cf0",
      "note": "Ogni venerdì sera.",
      "params": "-AgentVersion {?Versione}",
      "last": { "Versione": "1.2.64" }
    }
  ]
}
```

`note`, `params` e `last` compaiono solo se non sono vuoti; `last` contiene
l'ultimo valore dato a ogni segnaposto.

## Sviluppo

Per lavorare sul plugin, collega la cartella invece di installarla: Tern la
ricarica a ogni salvataggio.

```powershell
tern plugin link C:\percorso\custom-script-buttons
tern plugin types C:\percorso\custom-script-buttons   # tern.d.luau per luau-lsp
```

`tern plugin unlink custom-script-buttons` scollega la cartella. Una copia
installata e una collegata con lo stesso id non possono convivere: prima di
installare, scollega.

| File | Contenuto |
| --- | --- |
| `plugin.toml` | Manifest |
| `host.luau` | Il blocco: vista, eventi, configurazione |
| `styles.css` | Stili del blocco |
| `run.ps1` | Avvia lo script, raccoglie l'output e inoltra l'input |
| `pick.ps1` | Selettori di Windows (file, cartella, colore) |

## Licenza

MIT, vedi [LICENSE](LICENSE).

---
🌍 Language / Lingua

- [🇮🇹 Leggi in Italiano](#-automatic-proxmox-nas-backup-italiano)
- [🇬🇧 Read in English](#-automatic-proxmox-nas-backup-english)

---

# 🇮🇹 Automatic Proxmox NAS Backup (Italiano)

## 🚀 Automatic Proxmox NAS Backup (v2.1.1)

[![Bash Script](https://img.shields.io/badge/language-Bash-4EAA25.svg)](https://www.gnu.org/software/bash/)
[![Proxmox](https://img.shields.io/badge/Platform-Proxmox-E57020.svg)](https://www.proxmox.com)

Script Bash che automatizza l'intera sequenza di backup di un host Proxmox su un NAS: accensione del NAS con Wake-on-LAN, attesa dello storage Proxmox, backup `vzdump` di LXC e VM con retention settimanale e mensile, sincronizzazione di cartelle con `rclone` e spegnimento del NAS. A fine processo invia un **report breve e leggibile** a Home Assistant e/o via email.

---

## 🌟 Novità Versione 2.1.0

- **Esclusioni per cartella (`.rclone-exclude`):** un file `.rclone-exclude` dentro una cartella sorgente aggiunge esclusioni valide solo per quella cartella (es. `build/` e `.gradle/` solo per i progetti di sviluppo).
- **File in uso come avviso:** se gli unici errori di rclone sono file modificati o cancellati durante la copia (es. una build in corso), la cartella viene segnalata con ⚠️ e il numero di file rimasti indietro, invece di ❌.

## 🌟 Novità Versione 2.0.0

- **Notifiche Home Assistant:** riepilogo breve sul telefono e report completo nelle notifiche persistenti di HA, con il nome del server nel titolo.
- **Report leggibile al posto del log:** una riga per ogni backup e cartella (dimensione, durata, file copiati), invece del log completo. Anche l'email, se attiva, contiene solo il report e le righe di errore.
- **Configurazione separata:** i dati personali stanno in `/root/avvia_nas_e_backup.conf`. Lo script si può aggiornare senza perdere la configurazione e pubblicare senza dati privati.
- **Errori rilevati davvero:** la versione precedente leggeva l'esito di `tee` invece di quello di `vzdump`/`rclone`, quindi un backup fallito risultava riuscito. Ora ogni errore viene riportato con il motivo.
- **NAS non raggiungibile gestito:** se il NAS non si accende entro il tempo limite, lo script si ferma e lo notifica (prima proseguiva comunque).
- **Controlli più affidabili:** stato dello storage letto da `pvesm status`, sblocco dei backup interrotti funzionante anche per le LXC (`pct unlock`).
- **NAS già acceso rispettato:** se il NAS era già acceso prima del backup, alla fine non viene spento.
- **Una sola esecuzione alla volta** (lock) e **log precedente conservato** (`.log.1`).
- **Opzioni per i test:** `monthly`, `novm`, `nosync`, `noshutdown`.

---

## 🛠️ Prerequisiti

Lo script va eseguito sull'**host Proxmox** come `root`.

- **Pacchetti:** `wakeonlan`, `ssh`, `showmount` (nfs-common), `rclone`, `curl` e `python3` (per Home Assistant), `mail` con Postfix solo se vuoi l'email.
- **Storage Proxmox:** uno storage NFS/SMB (default `NAS`) che punta alla cartella di backup sul NAS.
- **SSH senza password:** la chiave pubblica di root dell'host deve essere autorizzata sul NAS (controlli e spegnimento). Per lo spegnimento l'utente deve poter eseguire il comando di spegnimento (default QNAP: `sudo /sbin/qpoweroff`).
- **rclone:** una remote configurata verso il NAS:
  ```bash
  curl https://rclone.org/install.sh | bash
  rclone config      # es. remote "nas_sftp" di tipo SFTP
  ```

## 📥 Installazione

```bash
wget -qO /root/avvia_nas_e_backup.sh https://raw.githubusercontent.com/fcaronte/proxmox_backup_to_nas/refs/heads/main/avvia_nas_e_backup.sh
chmod +x /root/avvia_nas_e_backup.sh
```

Poi crea il file di configurazione `/root/avvia_nas_e_backup.conf` (vedi sotto) e aggiungi il cron, per esempio ogni domenica all'1:00:

```bash
0 1 * * 0 /root/avvia_nas_e_backup.sh >/dev/null 2>&1
```

---

## ⚙️ Configurazione

Lo script contiene solo valori di esempio: i tuoi dati vanno in `/root/avvia_nas_e_backup.conf`, che li sovrascrive. Le variabili non presenti nel file mantengono il default. **Se il file manca, lo script si ferma subito con un errore.** Esempio:

```bash
# Opzioni
ENABLE_RSYNC="true"
ENABLE_WEEKLY_BACKUP="true"
ENABLE_MONTHLY_BACKUP="true"
ENABLE_SHUTDOWN_NAS="true"
ENABLE_HA_NOTIFICATION="true"
ENABLE_EMAIL_NOTIFICATION="false"
DESTINATARIO_EMAIL="tua@email.it"

# NAS
MAC_ADDRESS="XX:XX:XX:XX:XX:XX"
NAS_USER="admin"
NAS_IP="192.168.1.10"
NAS_POWEROFF_CMD="sudo /sbin/qpoweroff"
PVE_STORAGE="NAS"
NAS_WAIT_MAX=600            # secondi massimi di attesa accensione
STORAGE_WAIT_MAX=150        # secondi massimi di attesa storage attivo

# rclone
RCLONE_REMOTE="nas_sftp"
RCLONE_TRASH_PATH="@Recycle"
RCLONE_DESTINATION_BASE="/share/MD0_DATA/BACKUP"
SOURCE_DIRS=(
    "/DATI/Foto/"
    "/DATI/NextCloud/"
)
RCLONE_OPTIONS=(
    -v --checkers 4 --transfers 1
    "--exclude" "*.tmp"
    "--exclude" "*.part"
)

# vzdump
VMS_TO_BACKUP_WEEKLY="100 101 102"
PRUNE_WEEKLY="keep-last=2"
VMS_TO_BACKUP_MONTHLY="200 201"
PRUNE_MONTHLY="keep-last=1"
```

| Variabile | Default | Descrizione |
| --- | --- | --- |
| `PVE_STORAGE` | `NAS` | Nome dello storage Proxmox sul NAS. |
| `NAS_POWEROFF_CMD` | `sudo /sbin/qpoweroff` | Comando di spegnimento eseguito via SSH. |
| `NAS_WAIT_MAX` / `NAS_CHECK_EVERY` | `600` / `20` | Attesa massima accensione NAS e intervallo dei controlli (secondi). |
| `STORAGE_WAIT_MAX` / `STORAGE_CHECK_EVERY` | `150` / `5` | Attesa massima storage attivo e intervallo (secondi). |
| `LOG_FILE` | `/root/avvia_nas_e_backup.log` | Log completo (il precedente diventa `.log.1`). |
| `VZDUMP_MODE` / `VZDUMP_COMPRESS` | `snapshot` / `zstd` | Modalità e compressione di `vzdump`. |
| `HA_PUSH_MAX` | `350` | Caratteri massimi della notifica push. |
| `HA_PERSISTENT` | `true` | Report completo nelle notifiche persistenti di HA. |

### 📂 Esclusioni per cartella

Le esclusioni in `RCLONE_OPTIONS` valgono per tutte le cartelle. Per esclusioni specifiche crea un file `.rclone-exclude` nella cartella sorgente, una regola per riga, con percorsi relativi alla cartella. Esempio per una cartella di sviluppo (`/DATI/Code-Server/.rclone-exclude`):

```text
**/build/**
**/.gradle/**
**/node_modules/**
/home-coder/.cache/**
*.lock
```

---

## 🚀 Utilizzo

| Comando | Descrizione |
| --- | --- |
| `avvia_nas_e_backup.sh` | Esecuzione completa (come da cron). |
| `avvia_nas_e_backup.sh monthly` | Forza anche il backup mensile. |
| `avvia_nas_e_backup.sh novm` | Salta i backup `vzdump` (solo sincronizzazione). |
| `avvia_nas_e_backup.sh nosync` | Salta la sincronizzazione rclone (solo backup). |
| `avvia_nas_e_backup.sh noshutdown` | Non spegne il NAS alla fine. |

Le opzioni si possono combinare, es. `avvia_nas_e_backup.sh novm noshutdown` per provare la sola sincronizzazione.

**Backup mensile:** viene eseguito automaticamente l'ultima domenica del mese, dopo quello settimanale.

---

## 🔑 Integrazione Home Assistant

Lo script usa lo stesso file degli altri script (`update-lxc.sh`, `update-os-lxc.sh`, `update-proxmox.sh`). Crea `/root/ha_secret.conf`:

```bash
HA_URL="https://tuo-ha.duckdns.org/api/services/notify/mobile_app_tuo_smartphone"
HA_TOKEN="Bearer TUO_TOKEN_LONG_LIVED"
```

Il token deve appartenere a un utente amministratore per creare le notifiche persistenti. Il titolo indica l'esito: `✅ Backup completato`, `⚠️ Backup con errori` o `❌ Backup non eseguito`, seguito dal nome del server.

Esempio di notifica:

```text
⚠️ Backup con errori - pve1

🖥️ pve1: backup 11/12 | cartelle 5/5 | 2h 14m
❌ 8012 (HomeAssistant): backup fallito (unable to create temporary directory)
⚠️ Code-Server: 3 file in uso durante la copia non aggiornati; i file cancellati non sono stati rimossi dal NAS
🔌 NAS acceso in 2m 40s
✅ 8005 (Syncthing): 1.2GB in 00:01:05
✅ NextCloud: 120 file copiati (3.4 GiB), 5 spostati nel cestino
✅ Gitea: nessuna modifica
📴 NAS spento
```

---

## 📋 Cosa fa esattamente lo script?

1. **Accensione NAS:** se il NAS non è già acceso, invia il Wake-on-LAN e attende che risponda via SSH e NFS.
2. **Storage Proxmox:** abilita lo storage e attende che risulti `active`.
3. **Backup `vzdump`:** uno per volta, rimuovendo prima eventuali lock rimasti da backup interrotti. L'ultima domenica del mese esegue anche il gruppo mensile.
4. **Sincronizzazione `rclone sync`:** per ogni cartella; i file eliminati o sostituiti finiscono nel cestino del NAS (`--backup-dir`).
5. **Spegnimento:** disabilita lo storage e spegne il NAS, solo se l'ha acceso lo script.
6. **Report:** console, log, Home Assistant e/o email.

## ⚠️ Avvertenze

- **File in uso:** rclone non copia un file che cambia durante la lettura. Escludi le cartelle rigenerabili (build, cache) e programma il backup quando non ci sono attività in corso.
- **Cancellazioni sul NAS:** se una cartella ha errori di lettura, rclone per sicurezza non elimina dal NAS i file cancellati in origine. Si allinea al primo giro senza errori.
- **Database attivi:** la copia a caldo dei file di un database (es. PostgreSQL di Immich) non è affidabile: escludili e affidati al backup `vzdump` della LXC.

---

# 🇬🇧 Automatic Proxmox NAS Backup (English)

## 🚀 Automatic Proxmox NAS Backup (v2.1.1)

[![Bash Script](https://img.shields.io/badge/language-Bash-4EAA25.svg)](https://www.gnu.org/software/bash/)
[![Proxmox](https://img.shields.io/badge/Platform-Proxmox-E57020.svg)](https://www.proxmox.com)

Bash script that automates the whole backup sequence of a Proxmox host to a NAS: Wake-on-LAN, waiting for the Proxmox storage, `vzdump` backups of LXCs and VMs with weekly and monthly retention, folder sync with `rclone`, and NAS shutdown. At the end it sends a **short, readable report** to Home Assistant and/or by email.

---

## 🌟 Version 2.1.0 Highlights

- **Per-folder excludes (`.rclone-exclude`):** a `.rclone-exclude` file inside a source folder adds excludes for that folder only (e.g., `build/` and `.gradle/` only for development projects).
- **Files in use as a warning:** if the only rclone errors are files changed or deleted during the copy (e.g., a running build), the folder is flagged with ⚠️ and the number of files left behind, instead of ❌.

## 🌟 Version 2.0.0 Highlights

- **Home Assistant notifications:** short summary on your phone and full report in HA persistent notifications, with the server name in the title.
- **Readable report instead of the log:** one line per backup and folder (size, duration, files copied) instead of the full log. The email, if enabled, contains only the report and the error lines.
- **Separate configuration:** personal data lives in `/root/avvia_nas_e_backup.conf`. The script can be updated without losing the configuration and published without private data.
- **Errors actually detected:** the previous version read the exit code of `tee` instead of `vzdump`/`rclone`, so a failed backup was reported as successful. Every error is now reported with its reason.
- **Unreachable NAS handled:** if the NAS doesn't power on in time, the script stops and notifies you (previously it carried on).
- **More reliable checks:** storage status read from `pvesm status`, and unlocking of interrupted backups now works for LXCs too (`pct unlock`).
- **NAS already on is respected:** if the NAS was already on before the backup, it is not shut down at the end.
- **One run at a time** (lock) and **previous log kept** (`.log.1`).
- **Test options:** `monthly`, `novm`, `nosync`, `noshutdown`.

---

## 🛠️ Requirements

Run the script on the **Proxmox host** as `root`.

- **Packages:** `wakeonlan`, `ssh`, `showmount` (nfs-common), `rclone`, `curl` and `python3` (for Home Assistant), `mail` with Postfix only if you want email.
- **Proxmox storage:** an NFS/SMB storage (default `NAS`) pointing to the backup folder on the NAS.
- **Passwordless SSH:** the host's root public key must be authorized on the NAS (checks and shutdown). The user must be allowed to run the shutdown command (QNAP default: `sudo /sbin/qpoweroff`).
- **rclone:** a remote configured towards the NAS:
  ```bash
  curl https://rclone.org/install.sh | bash
  rclone config      # e.g. remote "nas_sftp" of type SFTP
  ```

## 📥 Installation

```bash
wget -qO /root/avvia_nas_e_backup.sh https://raw.githubusercontent.com/fcaronte/proxmox_backup_to_nas/refs/heads/main/avvia_nas_e_backup.sh
chmod +x /root/avvia_nas_e_backup.sh
```

Then create the configuration file `/root/avvia_nas_e_backup.conf` (see the Italian section for a full example) and add the cron job, e.g. every Sunday at 01:00:

```bash
0 1 * * 0 /root/avvia_nas_e_backup.sh >/dev/null 2>&1
```

---

## ⚙️ Configuration

The script only contains example values: your data goes in `/root/avvia_nas_e_backup.conf`, which overrides them. Variables missing from the file keep their default. **If the file is missing, the script stops immediately with an error.**

| Variable | Default | Description |
| --- | --- | --- |
| `MAC_ADDRESS`, `NAS_IP`, `NAS_USER` | — | NAS network data for WOL and SSH. |
| `PVE_STORAGE` | `NAS` | Name of the Proxmox storage on the NAS. |
| `NAS_POWEROFF_CMD` | `sudo /sbin/qpoweroff` | Shutdown command run over SSH. |
| `NAS_WAIT_MAX` / `NAS_CHECK_EVERY` | `600` / `20` | Max wait for the NAS to power on and check interval (seconds). |
| `STORAGE_WAIT_MAX` / `STORAGE_CHECK_EVERY` | `150` / `5` | Max wait for the storage to become active and interval (seconds). |
| `RCLONE_REMOTE`, `RCLONE_DESTINATION_BASE`, `RCLONE_TRASH_PATH` | — | rclone remote, destination path and trash folder on the NAS. |
| `SOURCE_DIRS`, `RCLONE_OPTIONS` | — | Folders to sync and global rclone options/excludes. |
| `VMS_TO_BACKUP_WEEKLY`, `VMS_TO_BACKUP_MONTHLY` | — | IDs of the LXCs/VMs to back up. |
| `PRUNE_WEEKLY`, `PRUNE_MONTHLY` | `keep-last=2` / `keep-last=1` | Retention. |
| `LOG_FILE` | `/root/avvia_nas_e_backup.log` | Full log (the previous one becomes `.log.1`). |
| `ENABLE_HA_NOTIFICATION`, `ENABLE_EMAIL_NOTIFICATION` | `true` / `false` | Notification channels. |

### 📂 Per-folder excludes

Create a `.rclone-exclude` file in a source folder, one rule per line, with paths relative to that folder:

```text
**/build/**
**/.gradle/**
**/node_modules/**
*.lock
```

---

## 🚀 Usage

| Command | Description |
| --- | --- |
| `avvia_nas_e_backup.sh` | Full run (as from cron). |
| `avvia_nas_e_backup.sh monthly` | Also force the monthly backup. |
| `avvia_nas_e_backup.sh novm` | Skip `vzdump` backups (sync only). |
| `avvia_nas_e_backup.sh nosync` | Skip rclone sync (backups only). |
| `avvia_nas_e_backup.sh noshutdown` | Don't shut down the NAS at the end. |

Options can be combined, e.g. `avvia_nas_e_backup.sh novm noshutdown` to test only the sync. The monthly backup runs automatically on the last Sunday of the month.

---

## 🔑 Home Assistant Integration

The script uses the same file as the other scripts (`update-lxc.sh`, `update-os-lxc.sh`, `update-proxmox.sh`). Create `/root/ha_secret.conf`:

```bash
HA_URL="https://your-ha.duckdns.org/api/services/notify/mobile_app_your_phone"
HA_TOKEN="Bearer YOUR_LONG_LIVED_TOKEN"
```

The token must belong to an administrator user to create persistent notifications. The title shows the outcome (`✅ Backup completato`, `⚠️ Backup con errori`, `❌ Backup non eseguito`) followed by the server name. See the Italian section for an example (notification texts are in Italian).

---

## 📋 What exactly does the script do?

1. **NAS power-on:** if the NAS isn't already on, sends Wake-on-LAN and waits for it to answer over SSH and NFS.
2. **Proxmox storage:** enables the storage and waits until it is `active`.
3. **`vzdump` backups:** one at a time, first removing locks left by interrupted backups. On the last Sunday of the month it also runs the monthly group.
4. **`rclone sync`:** for each folder; deleted or replaced files go to the NAS trash folder (`--backup-dir`).
5. **Shutdown:** disables the storage and shuts down the NAS, only if the script powered it on.
6. **Report:** console, log, Home Assistant and/or email.

## ⚠️ Warnings

- **Files in use:** rclone doesn't copy a file that changes while being read. Exclude regenerable folders (builds, caches) and schedule the backup when nothing is running.
- **Deletions on the NAS:** if a folder has read errors, rclone won't delete from the NAS the files removed at the source, for safety. It catches up on the first run without errors.
- **Live databases:** hot-copying database files (e.g., Immich's PostgreSQL) isn't reliable: exclude them and rely on the LXC's `vzdump` backup.

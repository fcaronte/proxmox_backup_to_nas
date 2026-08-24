#!/bin/bash

# ==============================================================================================
# SCRIPT DI BACKUP AUTOMATICO - by fcaronte
#
# Questo script esegue le seguenti operazioni:
# 1. Accende il NAS tramite Wake-on-LAN.
# 2. Attende che il NAS sia online e accessibile.
# 3. Esegue backup di VM di Proxmox (settimanali/mensili).
# 4. Sincronizza cartelle di dati usando rclone (rsync-like).
# 5. Invia una notifica email con il log completo.
# 6. (Opzionale) Spegne il NAS.
#
# ==============================================================================================

# --- CONFIGURAZIONE INIZIALE DI RCLONE ---
# Per usare rclone, devi prima installarlo e configurare una "remote".
# 1. Installazione: curl https://rclone.org/install.sh | sudo bash
# 2. Configurazione: rclone config
# Durante la configurazione, scegli un nome per la remote (es. 'nas_sftp') e seleziona
# 'SFTP' come tipo di storage. Inserisci i dati di accesso del tuo NAS (IP, utente, password).
# La remote 'nas_sftp' verrà usata in questo script.
# ==============================================================================================

# --- Opzioni di Esecuzione (abilita/disabilita con "true" o "false") ---
ENABLE_RSYNC="true"
ENABLE_WEEKLY_BACKUP="true"
ENABLE_MONTHLY_BACKUP="true"
ENABLE_SHUTDOWN_NAS="true"
ENABLE_EMAIL_NOTIFICATION="true"
# --------------------------------------------------------------------

# --- Configurazione Email ---
DESTINATARIO_EMAIL="tua.qui.la.tua.email"
EMAIL_SUBJECT_SUCCESS="Backup Proxmox Completato"
EMAIL_SUBJECT_FAILURE="ERRORE: Backup Proxmox Fallito"
EMAIL_BODY=""
# ----------------------------

# Indirizzo MAC del NAS (sostituisci questo)
MAC_ADDRESS="XX:XX:XX:XX:XX:XX" # Metti il MAC del tuo NAS
NAS_USER="admin"         # Esempio: "admin" o "utente"
NAS_IP="xxx.xxx.xxx.x"           # Sostituisci con l'IP del tuo NAS
RSYNC_LOG="/root/avvia_nas_e_backup.log"

# Variabili per rclone
RCLONE_REMOTE="nas_sftp" # NOME esatto della remote che hai configurato con rclone config
RCLONE_TRASH_PATH="@Recycle" # Nome della cartella cestino sul NAS
RCLONE_DESTINATION_BASE="/share/MD0_DATA/BACKUP" # <<<<<< PERCORSO CORRETTO

# --- CONFIGURAZIONE SINCRONIZZAZIONE DATI ---
# Inserisci i percorsi delle cartelle da sottoporre a backup su Proxmox.
# Aggiungi o rimuovi percorsi a piacimento, uno per riga.
# Assicurati che i percorsi esistano e che l'utente che esegue lo script abbia i permessi di lettura.
declare -a SOURCE_DIRS=(
    "/DATI/BACKUP-FOTO/"
    "/DATI/NextCloud/"
    "/DATI/Salvataggi/"
    "/root/"
)

# Opzioni rclone (per maggiori dettagli consultare la documentazione)
# Per escludere file o cartelle, usa i flag '--exclude' e '--exclude-from'.
# Esempi:
# --exclude "file_da_escludere.txt"
# --exclude "cartella_da_escludere/**"
#
# Le esclusioni si applicano in modo globale a tutti i backup rclone.
declare -a RCLONE_OPTIONS=(
    -v
    # Modifica: "--transfers 4" è diviso in due elementi per gestire lo spazio
    --transfers
    4
    # Immich: Dati critici (DB Live, File di Stato, Cache/Video)
    "--exclude" "/Immich/postgres/**"       # Esclude il DB live non sicuro
    "--exclude" "**/.immich"                # Esclude i file di stato Immich
    "--exclude" "/Immich/thumbs/**"         # Esclude le miniature rigenerabili
    "--exclude" "/Immich/encoded-video/**"  # Esclude i video codificati rigenerabili
    "--exclude" "/Immich/upload/**"         # Esclude i file temporanei di upload

    # Generale/Sistema/Editor
    "--exclude" "avvia_nas_e_backup.log"    # File di log del backup

    # File Temporanei Comuni
    "--exclude" "*.tmp"
    "--exclude" "*.stat"
    "--exclude" "*.part"                    # File parziali

    # Metadati di Sistema Operativo
    "--exclude" ".DS_Store"                 # Metadati macOS
    "--exclude" "Thumbs.db"                 # Cache miniature Windows
    "--exclude" "desktop.ini"               # Metadati cartelle Windows
    "--exclude" "@eaDir/**"                 # Metadati Synology
    "--exclude" "._*"                       # File risorsa macOS

    # File di Backup (Tilde)
    "--exclude" "~*"                        # Backup tilde non nascosti
    "--exclude" ".~*"                       # Backup tilde nascosti
    "--exclude" "*~*"                       # Backup tilde non nascosti in mezzo

    # Cestini e Versioning
    "--exclude" ".stfolder/**"              # Syncthing (percorso intermedio)
    "--exclude" ".stversions/**"            # Syncthing Versioning
    "--exclude" ".stignore"                 # Syncthing Config
    "--exclude" "**/@Recycle"               # Cestino Synology/NAS
    "--exclude" "**/@tmp"                   # Temporanei Synology/NAS
    "--exclude" "**/@Trash/**"              # Cestino Linux/Unix

    # Cestino Windows (Ora gestito correttamente)
    "--exclude" "\$RECYCLE.BIN/**"          # Cestino Windows
    "--exclude" "System Volume Information/**" # Metadati/Ripristino Windows
)
# -------------------------------------------

# Variabili di Attesa
MAX_ATTEMPTS_NAS=3    # 10 minuti di attesa max
SLEEP_TIME_NAS=200
MAX_ATTEMPTS_PROXMOX=30  # 2.5 min di attesa max
SLEEP_TIME_PROXMOX=5

# --- CONFIGURAZIONE BACKUP SETTIMANALE ---
# Elenco degli ID delle VM da backuppare (separati da spazio)
VMS_TO_BACKUP_WEEKLY="8005 8006 8012 8013 8014 8015 8254 8007 8018 8019 8011"
# Numero di backup da conservare (prune-backups 'keep-last=X')
PRUNE_WEEKLY="keep-last=2"
# ----------------------------------------

# --- CONFIGURAZIONE BACKUP MENSIALE ---
# Elenco degli ID delle VM da backuppare (separati da spazio)
VMS_TO_BACKUP_MONTHLY="8008 8016 8017 78008 78017"
# Numero di backup da conservare (prune-backups 'keep-last=X')
PRUNE_MONTHLY="keep-last=1"
# -------------------------------------


# Funzione per inviare l'email tramite il comando 'mail' (usa la configurazione di Postfix)
send_email() {
    if [ "$ENABLE_EMAIL_NOTIFICATION" == "true" ]; then
        local subject="$1"
        local log_content="$2" # Il log completo viene passato come $2

        echo "Invio email di notifica a $DESTINATARIO_EMAIL con oggetto: $subject tramite Postfix." | tee -a "$RSYNC_LOG"

        # Usa il pipe per inviare l'oggetto e il log completo al destinatario
        (
            echo -e "Il log completo è allegato di seguito.\n" # Corpo breve
            echo -e "$log_content" # Incolla il contenuto del log
        ) | mail -s "$subject" "$DESTINATARIO_EMAIL"

        if [ $? -ne 0 ]; then
            echo "AVVISO: L'invio dell'email tramite 'mail' è fallito (verifica il log di Postfix)." | tee -a "$RSYNC_LOG"
        fi
    else
        echo "Notifiche email disabilitate." | tee -a "$RSYNC_LOG"
    fi
}

# Funzione per sbloccare le VM bloccate
unlock_vms() {
    for vm_id in "$@"; do
        status=$(qm status "$vm_id" | awk '{print "$2"}')
        if [ "$status" == "stopped" ]; then
            if qm config "$vm_id" | grep -q "lock: backup"; then
                echo "La VM $vm_id è bloccata. Provo a sbloccarla..." | tee -a "$RSYNC_LOG"
                qm unlock "$vm_id"
                if [ $? -ne 0 ]; then
                    echo "Errore nello sblocco della VM $vm_id. Il backup potrebbe fallire." | tee -a "$RSYNC_LOG"
                fi
            fi
        fi
    done
}

# Nuova funzione per eseguire il backup di Proxmox
perform_proxmox_backup() {
    local vm_list="$1"
    local prune_settings="$2"
    local backup_type="$3"

    for vm_id in $vm_list; do
        echo "Avvio backup $backup_type per VM ID $vm_id..." | tee -a "$RSYNC_LOG"

        # Sblocco la VM prima del backup individuale
        unlock_vms "$vm_id"

        # Esegue il backup usando l'opzione notes-template per aggiungere il nome della VM nelle note
        vzdump "$vm_id" --storage NAS --mode snapshot --compress zstd --prune-backups "$prune_settings" --notes-template '{{guestname}}' 2>&1 | tee -a "$RSYNC_LOG"

        if [ $? -ne 0 ]; then
            echo "ERRORE: Backup di $vm_id fallito." | tee -a "$RSYNC_LOG"
            BACKUP_STATUS="failure"
        fi
        echo "Backup di $vm_id completato." | tee -a "$RSYNC_LOG"
    done
}

# --- Inizio del processo di backup ---
echo "Inizio operazione di backup completa." | tee "$RSYNC_LOG"

# -----------------
# Inizializza la variabile di stato per il backup.
BACKUP_STATUS="success"
# -----------------

echo "Avvio sequenza di accensione: invio pacchetto WOL a $MAC_ADDRESS" | tee -a "$RSYNC_LOG"
/usr/bin/wakeonlan "$MAC_ADDRESS"

echo "In attesa che il NAS sia online..." | tee -a "$RSYNC_LOG"

# 1. Attendiamo che il NAS risponda al ping/ssh
for i in $(seq 1 $MAX_ATTEMPTS_NAS); do
    # Check robusto: risponde via SSH e NFS
    if ssh -o BatchMode=yes -o ConnectTimeout=5 "$NAS_USER"@"$NAS_IP" exit >/dev/null 2>&1 && showmount -e "$NAS_IP" >/dev/null 2>&1; then
        echo "NAS online e accessibile via SSH/NFS (Controllo iniziale)!" | tee -a "$RSYNC_LOG"

        # ---> ABILITA LO STORAGE IN PROXMOX <---
	    echo "Abilitazione dello storage Proxmox 'NAS'..." | tee -a "$RSYNC_LOG"
	    pvesm set NAS --disable 0
        sleep 15

        break
    fi
    echo "Tentativo $i di $MAX_ATTEMPTS_NAS. NAS non ancora pronto. Attesa di $SLEEP_TIME_NAS secondi..." | tee -a "$RSYNC_LOG"
    sleep "$SLEEP_TIME_NAS"
done

if [ "$i" -gt "$MAX_ATTEMPTS_NAS" ]; then
    echo "Errore: il NAS non ha risposto entro il tempo limite per l'accensione. Operazione annullata." | tee -a "$RSYNC_LOG"
    send_email "ERRORE CRITICO BACKUP" "Il NAS non ha risposto a Wake-on-LAN o ai check di rete."
    exit 1
fi

# 2. Ora, attendiamo che Proxmox attivi lo storage NFS (IL CHECK PIÙ IMPORTANTE)
echo "NAS acceso. In attesa che lo storage Proxmox 'NAS' sia attivo..." | tee -a "$RSYNC_LOG"

attempt=1
while [ "$attempt" -le "$MAX_ATTEMPTS_PROXMOX" ]; do

    # Esegui il comando e verifica il codice di uscita di grep. 
    # 'grep -q active' cerca la parola 'active' in qualsiasi punto dell'output.
    if pvesh get /nodes/$(hostname)/storage/NAS/status 2>/dev/null | grep -q 'active'; then
        echo "Proxmox storage 'NAS' è pronto! Uscita immediata al tentativo $attempt." | tee -a "$RSYNC_LOG"
        break  # <--- Uscita immediata
    fi

    echo "Tentativo $attempt di $MAX_ATTEMPTS_PROXMOX. Storage 'NAS' non attivo. Attesa di $SLEEP_TIME_PROXMOX secondi..." | tee -a "$RSYNC_LOG"
    sleep "$SLEEP_TIME_PROXMOX"
    attempt=$((attempt + 1))
done

# La verifica finale usa la variabile 'attempt' aggiornata
if [ "$attempt" -gt "$MAX_ATTEMPTS_PROXMOX" ]; then
    echo "Errore: lo storage Proxmox 'NAS' non è diventato attivo. Operazione annullata." | tee -a "$RSYNC_LOG"
    if [ "$ENABLE_SHUTDOWN_NAS" == "true" ]; then
        ssh "$NAS_USER"@"$NAS_IP" "sudo /sbin/qpoweroff"
    fi
    send_email "ERRORE BACKUP" "Il NAS è online, ma lo storage Proxmox non è stato attivato in tempo."
    exit 1
fi

# ESECUZIONE DEL BACKUP DI PROXMOX
if [ "$ENABLE_WEEKLY_BACKUP" == "true" ] || [ "$ENABLE_MONTHLY_BACKUP" == "true" ]; then
    echo "Verifico il giorno della settimana..." | tee -a "$RSYNC_LOG"
    CURRENT_DAY=$(date +%a)

    LAST_SUNDAY_OF_MONTH=$(date -d "$(date +%Y-%m-01) +1 month -1 day" +%a)
    if [ "$LAST_SUNDAY_OF_MONTH" == "Sun" ]; then
        LAST_SUNDAY_OF_MONTH=$(date -d "$(date +%Y-%m-01) +1 month -1 day")
    else
        LAST_SUNDAY_OF_MONTH=$(date -d "$(date +%Y-%m-01) +1 month -1 day -$(date -d "$(date +%Y-%m-01) +1 month -1 day" +%w) days")
    fi

    if [ "$(date +%F)" == "$(date -d "$LAST_SUNDAY_OF_MONTH" +%F)" ] && [ "$ENABLE_MONTHLY_BACKUP" == "true" ]; then
        echo "È l'ultima domenica del mese. Avvio i job settimanale e mensile." | tee -a "$RSYNC_LOG"
        perform_proxmox_backup "$VMS_TO_BACKUP_WEEKLY" "$PRUNE_WEEKLY" "Weekly"
        perform_proxmox_backup "$VMS_TO_BACKUP_MONTHLY" "$PRUNE_MONTHLY" "Monthly"
    elif [ "$ENABLE_WEEKLY_BACKUP" == "true" ]; then
        echo "Avvio il solo job settimanale." | tee -a "$RSYNC_LOG"
        perform_proxmox_backup "$VMS_TO_BACKUP_WEEKLY" "$PRUNE_WEEKLY" "Weekly"
    fi
else
    echo "Backup delle VM disabilitato." | tee -a "$RSYNC_LOG"
fi

if [ "$BACKUP_STATUS" == "failure" ]; then
    echo "Errore durante il backup delle VM. Nonostante l'errore, procedo con la sincronizzazione dei file." | tee -a "$RSYNC_LOG"
fi

# ESECUZIONE DELLA SINCRONIZZAZIONE RCLONE
if [ "$ENABLE_RSYNC" == "true" ]; then
    echo "Eseguo la sincronizzazione dei dati con rclone..." | tee -a "$RSYNC_LOG"
    echo "--- Inizio Sincronizzazione rclone ---" | tee -a "$RSYNC_LOG"

    # Per ogni cartella nell'array, eseguiamo la sincronizzazione
    for source_dir in "${SOURCE_DIRS[@]}"; do
        # Estrae solo il nome della cartella dal percorso completo
        folder_name=$(basename "$source_dir")

        echo "Sincronizzazione di $source_dir con rclone..." | tee -a "$RSYNC_LOG"

        # Sincronizzazione con spostamento dei file eliminati nel cestino
        # Aggiunge esplicitamente "BACKUP/" al percorso di destinazione
        rclone sync \
            "${RCLONE_OPTIONS[@]}" \
            --backup-dir "$RCLONE_REMOTE:$RCLONE_DESTINATION_BASE/$RCLONE_TRASH_PATH/$folder_name/" \
            "$source_dir" \
            "$RCLONE_REMOTE:$RCLONE_DESTINATION_BASE/$folder_name/" \
            2>&1 | tee -a "$RSYNC_LOG"

        if [ $? -ne 0 ]; then
            echo "Errore rclone per la cartella $source_dir. Il backup potrebbe essere incompleto." | tee -a "$RSYNC_LOG"
            BACKUP_STATUS="failure"
        fi
    done

    echo "Sincronizzazione dei dati completata: $(date)" | tee -a "$RSYNC_LOG"
    echo "--- Fine Sincronizzazione rclone ---" | tee -a "$RSYNC_LOG"
else
    echo "Sincronizzazione rclone disabilitata." | tee -a "$RSYNC_LOG"
fi

# Spegnimento del NAS
if [ "$ENABLE_SHUTDOWN_NAS" == "true" ]; then

    # ---> DISABILITA LO STORAGE IN PROXMOX <---
    echo "Disabilitazione dello storage Proxmox 'NAS' prima dello spegnimento" | tee -a "$RSYNC_LOG"
    pvesm set NAS --disable 1
    
    echo "Spegnimento del NAS." | tee -a "$RSYNC_LOG"
    ssh "$NAS_USER"@"$NAS_IP" "sudo /sbin/qpoweroff"
else
    echo "Spegnimento del NAS disabilitato." | tee -a "$RSYNC_LOG"
fi

# -----------------
# La logica finale controlla lo stato della variabile e invia l'email corretta.
if [ "$BACKUP_STATUS" == "success" ]; then
    EMAIL_BODY="Il backup di Proxmox è stato completato con successo.\n\nLog Completo:\n$(cat "$RSYNC_LOG")"
    send_email "$EMAIL_SUBJECT_SUCCESS" "$EMAIL_BODY"
    exit 0
else
    EMAIL_BODY="Il backup di Proxmox è fallito.\n\nLog Completo:\n$(cat "$RSYNC_LOG")"
    send_email "$EMAIL_SUBJECT_FAILURE" "$EMAIL_BODY"
    exit 1
fi

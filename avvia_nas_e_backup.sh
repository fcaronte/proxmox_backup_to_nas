#!/bin/bash

# ==============================================================================================
# SCRIPT: avvia_nas_e_backup.sh - by fcaronte
# VERSIONE: 2.1.1
#
# 1. Accende il NAS tramite Wake-on-LAN (se non è già acceso).
# 2. Attende che il NAS sia raggiungibile e abilita lo storage Proxmox.
# 3. Esegue i backup vzdump di LXC/VM (settimanali e, l'ultima domenica del mese, mensili).
# 4. Sincronizza le cartelle di dati sul NAS con rclone.
# 5. Spegne il NAS (solo se l'ha acceso lo script) e disabilita lo storage.
# 6. Invia un report breve: notifica Home Assistant e/o email.
#
# Esclusioni per singola cartella: crea un file ".rclone-exclude" nella cartella sorgente
# (una regola per riga, percorsi relativi alla cartella, es. "/build/**").
#
# I DATI PERSONALI (MAC, IP, email, cartelle, ID) vanno in CONFIG_FILE, che sovrascrive
# i valori di default qui sotto. Così lo script si può aggiornare senza perdere la configurazione.
#
# Opzioni:
#   monthly      forza anche il backup mensile
#   novm         salta i backup vzdump
#   nosync       salta la sincronizzazione rclone
#   noshutdown   non spegne il NAS alla fine
# ==============================================================================================

# Cron parte con un PATH ridotto, senza /usr/sbin (showmount, pvesm, qm, pct)
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

CONFIG_FILE="/root/avvia_nas_e_backup.conf"

# ======================= CONFIGURAZIONE DI DEFAULT (sovrascritta da CONFIG_FILE) =======================

# --- Opzioni di esecuzione ---
ENABLE_RSYNC="true"
ENABLE_WEEKLY_BACKUP="true"
ENABLE_MONTHLY_BACKUP="true"
ENABLE_SHUTDOWN_NAS="true"
ENABLE_HA_NOTIFICATION="true"        # usa /root/ha_secret.conf, come gli altri script
ENABLE_EMAIL_NOTIFICATION="false"    # email con report breve (non più il log completo)

# --- Email ---
DESTINATARIO_EMAIL="tua@email.it"

# --- NAS ---
MAC_ADDRESS="XX:XX:XX:XX:XX:XX"
NAS_USER="admin"
NAS_IP="192.168.1.x"
NAS_POWEROFF_CMD="sudo /sbin/qpoweroff"    # comando di spegnimento via SSH (QNAP)
PVE_STORAGE="NAS"                          # nome dello storage Proxmox sul NAS
NAS_WAIT_MAX=600                           # secondi massimi di attesa accensione NAS
NAS_CHECK_EVERY=20                         # ogni quanti secondi ricontrollare il NAS
STORAGE_WAIT_MAX=150                       # secondi massimi di attesa storage Proxmox attivo
STORAGE_CHECK_EVERY=5

LOG_FILE="/root/avvia_nas_e_backup.log"    # il log precedente viene conservato come .1

# --- rclone ---
RCLONE_REMOTE="nas_sftp"
RCLONE_TRASH_PATH="@Recycle"
RCLONE_DESTINATION_BASE="/share/MD0_DATA/BACKUP"

declare -a SOURCE_DIRS=(
    "/DATI/esempio/"
)

declare -a RCLONE_OPTIONS=(
    -v
    --checkers 4
    --transfers 1
    "--exclude" "*.tmp"
    "--exclude" "*.part"
)

# --- vzdump ---
VMS_TO_BACKUP_WEEKLY=""
PRUNE_WEEKLY="keep-last=2"
VMS_TO_BACKUP_MONTHLY=""
PRUNE_MONTHLY="keep-last=1"
VZDUMP_MODE="snapshot"
VZDUMP_COMPRESS="zstd"

# --- Home Assistant ---
HA_PUSH_MAX=350
HA_PERSISTENT=true
HA_CLICK_URL=""

# ======================================================================================================

[ -f "$CONFIG_FILE" ] && source "$CONFIG_FILE"

SCRIPT_VERSION="2.1.1"
HOST_NAME=$(hostname -s)
HOST_IP=$(hostname -I | awk '{print $1}')

FORCE_MONTHLY=false
SKIP_VM=false
SKIP_SYNC=false
NO_SHUTDOWN=false
for ARG in "$@"; do
    case "$ARG" in
        monthly|--monthly)         FORCE_MONTHLY=true ;;
        novm|--novm)               SKIP_VM=true ;;
        nosync|--nosync)           SKIP_SYNC=true ;;
        noshutdown|--noshutdown)   NO_SHUTDOWN=true ;;
        -h|--help)                 sed -n '3,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)                         echo "Opzione sconosciuta: $ARG"; exit 1 ;;
    esac
done

# Una sola esecuzione alla volta
exec 9>/run/avvia_nas_e_backup.lock
if ! flock -n 9; then
    echo "Un backup è già in corso. Uscita."
    exit 1
fi

# Log: conserva il precedente
[ -f "$LOG_FILE" ] && mv -f "$LOG_FILE" "$LOG_FILE.1"
: > "$LOG_FILE"

declare -a REPORT
N_ERR=0
N_WARN=0
VM_OK=0; VM_TOT=0
DIR_OK=0; DIR_TOT=0
NAS_WAS_ON=false
STORAGE_WAS_DISABLED=false
IS_MONTHLY=false

# ======================================================================================================
# FUNZIONI
# ======================================================================================================

log() { echo "[$(date '+%H:%M:%S')] $*" | tee -a "$LOG_FILE"; }

add() {
    REPORT+=("$1")
    [[ "$1" == "❌"* ]] && ((N_ERR++))
    [[ "$1" == "⚠️"* ]] && ((N_WARN++))
    log "$1"
}

fmt_durata() {
    local S=$1
    if [ "$S" -ge 3600 ]; then printf '%dh %02dm' $((S/3600)) $((S%3600/60))
    elif [ "$S" -ge 60 ]; then printf '%dm %02ds' $((S/60)) $((S%60))
    else printf '%ds' "$S"; fi
}

nas_pronto() {
    ssh -o BatchMode=yes -o ConnectTimeout=5 "$NAS_USER@$NAS_IP" exit >/dev/null 2>&1 \
        && showmount -e "$NAS_IP" >/dev/null 2>&1
}

storage_attivo() {
    [ "$(pvesm status --storage "$PVE_STORAGE" 2>/dev/null | awk 'NR==2 {print $3}')" = "active" ]
}

storage_disabilitato() {
    pvesh get "/storage/$PVE_STORAGE" --output-format json 2>/dev/null | grep -q '"disable":1'
}

# Spegne il NAS solo se l'ha acceso lo script; disabilita lo storage come era prima
chiudi_nas() {
    if [ "$NAS_WAS_ON" = true ]; then
        log "Il NAS era già acceso prima del backup: lo lascio acceso."
        [ "$STORAGE_WAS_DISABLED" = true ] && pvesm set "$PVE_STORAGE" --disable 1
        add "🔌 NAS lasciato acceso (era già acceso)"
        return
    fi
    if [ "$ENABLE_SHUTDOWN_NAS" != "true" ] || [ "$NO_SHUTDOWN" = true ]; then
        add "🔌 NAS lasciato acceso (spegnimento disattivato)"
        return
    fi
    log "Disabilito lo storage '$PVE_STORAGE' e spengo il NAS..."
    pvesm set "$PVE_STORAGE" --disable 1
    if ssh -o BatchMode=yes -o ConnectTimeout=10 "$NAS_USER@$NAS_IP" "$NAS_POWEROFF_CMD" >>"$LOG_FILE" 2>&1; then
        add "📴 NAS spento"
    else
        add "⚠️ Spegnimento del NAS non riuscito (controlla SSH/sudo)"
    fi
}

# Nome e tipo del guest
nome_guest() {
    local ID=$1 N
    if [ -f "/etc/pve/lxc/$ID.conf" ]; then
        N=$(awk '/^hostname:/ {print $2; exit}' "/etc/pve/lxc/$ID.conf")
        echo "ct ${N:-CT}"
    elif [ -f "/etc/pve/qemu-server/$ID.conf" ]; then
        N=$(awk '/^name:/ {print $2; exit}' "/etc/pve/qemu-server/$ID.conf")
        echo "vm ${N:-VM}"
    fi
}

# Rimuove un lock "backup" rimasto da un backup interrotto (solo se nessun vzdump è in corso)
sblocca() {
    local ID=$1 TYPE=$2 CONF
    [ "$TYPE" = "ct" ] && CONF="/etc/pve/lxc/$ID.conf" || CONF="/etc/pve/qemu-server/$ID.conf"
    grep -q '^lock: backup' "$CONF" 2>/dev/null || return 0
    if pgrep -x vzdump >/dev/null; then
        log "$ID ha un lock di backup ma un altro vzdump è in corso: non lo tocco."
        return 0
    fi
    log "$ID bloccato da un backup precedente interrotto: sblocco."
    if [ "$TYPE" = "ct" ]; then pct unlock "$ID"; else qm unlock "$ID"; fi
}

backup_guest() {
    local ID=$1 PRUNE=$2 TIPO=$3
    local INFO TYPE NAME LABEL OUT RC SIZE TIME ERR
    ((VM_TOT++))

    INFO=$(nome_guest "$ID")
    if [ -z "$INFO" ]; then
        add "⚠️ $ID: guest non trovato, saltato"
        return
    fi
    TYPE=${INFO%% *}; NAME=${INFO#* }
    LABEL="$ID ($NAME)"
    [ "$TIPO" = "mensile" ] && LABEL="$LABEL [mensile]"

    log "Backup $TIPO di $LABEL..."
    sblocca "$ID" "$TYPE"

    OUT=$(mktemp)
    vzdump "$ID" --storage "$PVE_STORAGE" --mode "$VZDUMP_MODE" --compress "$VZDUMP_COMPRESS" \
        --prune-backups "$PRUNE" --notes-template '{{guestname}}' >"$OUT" 2>&1
    RC=$?
    cat "$OUT" >> "$LOG_FILE"

    SIZE=$(grep -oP 'archive file size: \K\S+' "$OUT" | tail -n 1)
    TIME=$(grep -oP 'Finished Backup of VM [0-9]+ \(\K[0-9:]+' "$OUT" | tail -n 1)
    if [ $RC -eq 0 ]; then
        ((VM_OK++))
        add "✅ $LABEL: ${SIZE:-?} in ${TIME:-?}"
    else
        ERR=$(grep -m1 'ERROR:' "$OUT" | sed 's/.*ERROR: *//' | cut -c1-120)
        add "❌ $LABEL: backup fallito (${ERR:-codice $RC})"
    fi
    rm -f "$OUT"
}

sync_cartella() {
    local SRC=$1 FOLDER OUT RC BYTES FILES DELETED ERRORS ERR MSG N_LAST N_REAL
    local -a EXTRA=()
    FOLDER=$(basename "$SRC")
    ((DIR_TOT++))

    if [ ! -d "$SRC" ]; then
        add "❌ $FOLDER: cartella $SRC non trovata"
        return
    fi

    # Esclusioni specifiche della cartella (percorsi relativi alla cartella, es. /build/**)
    if [ -f "$SRC/.rclone-exclude" ]; then
        EXTRA=(--exclude-from "$SRC/.rclone-exclude")
        log "Uso le esclusioni di $SRC.rclone-exclude"
    fi

    log "Sincronizzazione di $SRC..."
    OUT=$(mktemp)
    rclone sync "${RCLONE_OPTIONS[@]}" "${EXTRA[@]}" --stats 30m \
        --backup-dir "$RCLONE_REMOTE:$RCLONE_DESTINATION_BASE/$RCLONE_TRASH_PATH/$FOLDER/" \
        "$SRC" "$RCLONE_REMOTE:$RCLONE_DESTINATION_BASE/$FOLDER/" >"$OUT" 2>&1
    RC=$?
    cat "$OUT" >> "$LOG_FILE"

    # Statistiche finali di rclone
    BYTES=$(grep -E '^[[:space:]]*Transferred:.*ETA' "$OUT" | tail -n 1 | sed -E 's/^[[:space:]]*Transferred:[[:space:]]*([^/]+)\/.*/\1/' | xargs)
    FILES=$(grep -E '^[[:space:]]*Transferred:' "$OUT" | grep -v 'ETA' | tail -n 1 | awk '{print $2}')
    DELETED=$(grep -E '^[[:space:]]*Deleted:' "$OUT" | tail -n 1 | awk '{print $2}')
    ERRORS=$(grep -E '^[[:space:]]*Errors:' "$OUT" | tail -n 1 | awk '{print $2}')

    if [ $RC -eq 0 ]; then
        ((DIR_OK++))
        if [ "${FILES:-0}" = "0" ] && [ "${DELETED:-0}" = "0" ]; then
            MSG="nessuna modifica"
        else
            MSG="${FILES:-0} file copiati (${BYTES:-0 B})"
            [ "${DELETED:-0}" != "0" ] && MSG+=", $DELETED spostati nel cestino"
        fi
        add "✅ $FOLDER: $MSG"
    else
        # Errori dell'ultimo tentativo e quanti NON sono dovuti a file in uso durante la copia
        N_LAST=$(grep -oP 'Attempt [0-9]+/[0-9]+ failed with \K[0-9]+' "$OUT" | tail -n 1)
        N_REAL=$(grep 'ERROR :' "$OUT" \
            | grep -vE 'source file is being updated|corrupted on transfer|failed to open source object: .*no such file or directory|not deleting (files|directories) as there were IO errors|Attempt [0-9]+/[0-9]+ failed' \
            | wc -l)
        if [ "$N_REAL" -eq 0 ] && grep -qE 'source file is being updated|corrupted on transfer' "$OUT"; then
            ((DIR_OK++))
            add "⚠️ $FOLDER: ${N_LAST:-alcuni} file in uso durante la copia non aggiornati; i file cancellati non sono stati rimossi dal NAS"
        else
            ERR=$(grep 'ERROR :' "$OUT" | grep -vE 'not deleting|Attempt [0-9]+/[0-9]+ failed' | head -n 1 | sed 's/.*ERROR : *//' | cut -c1-120)
            add "❌ $FOLDER: ${N_LAST:-${ERRORS:-?}} errori rclone (${ERR:-codice $RC})"
        fi
    fi
    rm -f "$OUT"
}

# --- Notifiche ---
setup_ha() {
    [ "$ENABLE_HA_NOTIFICATION" = "true" ] || return 1
    [ -f /root/ha_secret.conf ] && source /root/ha_secret.conf
    HA_BASE_URL="${HA_BASE_URL:-${HA_URL%%/api/*}}"
    [ -n "$HA_URL" ] && [ -n "$HA_TOKEN" ]
}

ha_post() {
    curl -k -s -m 20 -X POST -H "Authorization: $HA_TOKEN" -H "Content-Type: application/json" \
         -d "$2" "$1" > /dev/null
}

invia_ha() {
    local PAYLOAD
    PAYLOAD=$(python3 -c '
import json, sys
title, msg, tag, url = sys.argv[1:5]
data = {"tag": tag}
if url:
    data["url"] = url
    data["clickAction"] = url
print(json.dumps({"title": title, "message": msg, "data": data}))
' "$1" "$2" "$3" "$HA_CLICK_URL")
    ha_post "$HA_URL" "$PAYLOAD"
}

invia_ha_persistente() {
    [ "$HA_PERSISTENT" = true ] && [ -n "$HA_BASE_URL" ] || return 0
    local PAYLOAD
    PAYLOAD=$(python3 -c '
import json, sys
title, msg, nid = sys.argv[1:4]
print(json.dumps({"title": title, "message": msg.replace("\n", "  \n"), "notification_id": nid}))
' "$1" "$2" "$3")
    ha_post "$HA_BASE_URL/api/services/persistent_notification/create" "$PAYLOAD"
}

componi_push() {
    local FOOTER=""
    [ "$HA_PERSISTENT" = true ] && FOOTER="Report completo nelle notifiche di HA."
    python3 -c '
import sys
summary, maxlen, footer = sys.argv[1], int(sys.argv[2]), sys.argv[3]
lines = [l for l in sys.stdin.read().splitlines() if l.strip()]
budget = maxlen - len(footer) - 30
out, used, shown = [summary], len(summary), 0
for l in lines:
    if used + 1 + len(l) > budget:
        break
    out.append(l); used += 1 + len(l); shown += 1
omitted = len(lines) - shown
if omitted:
    out.append(("... altre %d righe. %s" % (omitted, footer)).strip())
print("\n".join(out))
' "$1" "$HA_PUSH_MAX" "$FOOTER"
}

# Report finale, notifiche e uscita
fine() {
    local RC=${1:-0} E FULL="" TITLE SUMMARY PUSH
    for E in "${REPORT[@]}"; do FULL+="$E"$'\n'; done

    if [ "${NAS_FAILED:-false}" = true ]; then
        TITLE="❌ Backup non eseguito - $HOST_NAME"
    elif [ "$N_ERR" -gt 0 ] || [ "$N_WARN" -gt 0 ]; then
        TITLE="⚠️ Backup con errori - $HOST_NAME"
    else
        TITLE="✅ Backup completato - $HOST_NAME"
    fi

    SUMMARY="🖥️ $HOST_NAME:"
    [ "$VM_TOT" -gt 0 ] && SUMMARY+=" backup $VM_OK/$VM_TOT |"
    [ "$DIR_TOT" -gt 0 ] && SUMMARY+=" cartelle $DIR_OK/$DIR_TOT |"
    [ "$IS_MONTHLY" = true ] && SUMMARY+=" mensile |"
    SUMMARY+=" $(fmt_durata $SECONDS)"

    echo "" | tee -a "$LOG_FILE"
    echo "=== REPORT ($TITLE) ===" | tee -a "$LOG_FILE"
    echo "$SUMMARY" | tee -a "$LOG_FILE"
    echo -n "$FULL" | tee -a "$LOG_FILE"

    if setup_ha; then
        PUSH=$( {
            for E in "${REPORT[@]}"; do [[ "$E" == "❌"* || "$E" == "⚠️"* ]] && echo "$E"; done
            for E in "${REPORT[@]}"; do [[ "$E" != "❌"* && "$E" != "⚠️"* ]] && echo "$E"; done
        } | componi_push "$SUMMARY" )
        invia_ha "$TITLE" "$PUSH" "backup_${HOST_NAME}"
        invia_ha_persistente "$TITLE" "$SUMMARY"$'\n'"$FULL"$'\n'"Log: $LOG_FILE" "backup_${HOST_NAME}"
        log "Notifica Home Assistant inviata."
    elif [ "$ENABLE_HA_NOTIFICATION" = "true" ]; then
        log "Notifica HA non inviata: HA_URL/HA_TOKEN mancanti in /root/ha_secret.conf"
    fi

    if [ "$ENABLE_EMAIL_NOTIFICATION" = "true" ]; then
        {
            echo "$SUMMARY"
            echo ""
            echo -n "$FULL"
            if [ "$N_ERR" -gt 0 ]; then
                echo ""
                echo "--- Righe di errore dal log ---"
                grep -E 'ERROR|Errore|failed' "$LOG_FILE" | tail -n 30
            fi
            echo ""
            echo "Log completo su $HOST_NAME: $LOG_FILE"
        } | mail -s "$TITLE" "$DESTINATARIO_EMAIL" \
            && log "Email inviata a $DESTINATARIO_EMAIL." \
            || log "Invio email non riuscito (controlla Postfix)."
    fi

    exit "$RC"
}

# ======================================================================================================
# ESECUZIONE
# ======================================================================================================

log "=== Backup v$SCRIPT_VERSION su $HOST_NAME ($HOST_IP) ==="

# 1. Accensione NAS
if nas_pronto; then
    NAS_WAS_ON=true
    log "Il NAS è già acceso."
else
    log "Invio Wake-on-LAN a $MAC_ADDRESS..."
    wakeonlan "$MAC_ADDRESS" >>"$LOG_FILE" 2>&1 || log "Attenzione: invio WOL non riuscito."

    NAS_OK=false
    WAITED=0
    while [ "$WAITED" -lt "$NAS_WAIT_MAX" ]; do
        sleep "$NAS_CHECK_EVERY"
        WAITED=$((WAITED + NAS_CHECK_EVERY))
        if nas_pronto; then NAS_OK=true; break; fi
        log "NAS non ancora pronto ($WAITED/${NAS_WAIT_MAX}s)..."
    done
    if [ "$NAS_OK" = false ]; then
        NAS_FAILED=true
        add "❌ NAS non raggiungibile (SSH/NFS) dopo $(fmt_durata "$NAS_WAIT_MAX"): nessun backup eseguito"
        fine 1
    fi
    add "🔌 NAS acceso in $(fmt_durata "$WAITED")"
fi

# 2. Storage Proxmox
storage_disabilitato && STORAGE_WAS_DISABLED=true
log "Abilito lo storage '$PVE_STORAGE'..."
pvesm set "$PVE_STORAGE" --disable 0

WAITED=0
until storage_attivo; do
    if [ "$WAITED" -ge "$STORAGE_WAIT_MAX" ]; then
        add "❌ Storage '$PVE_STORAGE' non attivo dopo $(fmt_durata "$STORAGE_WAIT_MAX"): nessun backup eseguito"
        chiudi_nas
        fine 1
    fi
    sleep "$STORAGE_CHECK_EVERY"
    WAITED=$((WAITED + STORAGE_CHECK_EVERY))
done
log "Storage '$PVE_STORAGE' attivo."

# 3. Backup vzdump
# Ultima domenica del mese: oggi è domenica e tra 7 giorni sarà un altro mese
if [ "$(date +%u)" = "7" ] && [ "$(date -d '+7 days' +%m)" != "$(date +%m)" ]; then
    IS_MONTHLY=true
fi
[ "$FORCE_MONTHLY" = true ] && IS_MONTHLY=true
[ "$ENABLE_MONTHLY_BACKUP" != "true" ] && IS_MONTHLY=false

if [ "$SKIP_VM" = true ]; then
    log "Backup vzdump saltati (opzione novm)."
else
    if [ "$ENABLE_WEEKLY_BACKUP" = "true" ]; then
        log "--- Backup settimanali ---"
        for ID in $VMS_TO_BACKUP_WEEKLY; do backup_guest "$ID" "$PRUNE_WEEKLY" "settimanale"; done
    fi
    if [ "$IS_MONTHLY" = true ]; then
        log "--- Backup mensili ---"
        for ID in $VMS_TO_BACKUP_MONTHLY; do backup_guest "$ID" "$PRUNE_MONTHLY" "mensile"; done
    fi
fi

# 4. Sincronizzazione rclone
if [ "$ENABLE_RSYNC" = "true" ] && [ "$SKIP_SYNC" = false ]; then
    log "--- Sincronizzazione rclone ---"
    for SRC in "${SOURCE_DIRS[@]}"; do sync_cartella "$SRC"; done
else
    log "Sincronizzazione rclone saltata."
fi

# 5. Spegnimento NAS
chiudi_nas

# 6. Report
[ "$N_ERR" -gt 0 ] && fine 1
fine 0

#!/usr/bin/env bash
# Avvia Spokkio in locale (Postgres + API + Web) e apre il browser.
# Lo lancia Spokkio.app: non serve usarlo a mano. Per fermarlo c'è
# scripts/spokkio-stop.sh, che l'app richiama quando la chiudi.
#
# Tutto il corpo è dentro main(): bash legge un file un pezzo alla volta
# mentre lo esegue, e l'aggiornamento automatico sovrascrive proprio questo
# file. Con una funzione bash ha già letto tutto prima di partire.

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/spokkio-common.sh
source "$ROOT_DIR/scripts/spokkio-common.sh"

API_PID=""
WEB_PID=""
NGROK_PID=""
NGROK_DOMAIN=""
NGROK_ALERTED=0
CLEANED_UP=0

cleanup() {
  [[ "$CLEANED_UP" == 1 ]] && return
  CLEANED_UP=1
  log "Arresto Spokkio..."
  kill_tree "$API_PID" TERM
  kill_tree "$WEB_PID" TERM
  sleep 1
  kill_tree "$API_PID" KILL
  kill_tree "$WEB_PID" KILL
  kill_tree "$NGROK_PID" TERM
  # Il PID file appartiene a questo processo solo se contiene ancora il suo PID.
  [[ "$(cat "$PID_FILE" 2>/dev/null)" == "$$" ]] && rm -f "$PID_FILE"
  log "Spokkio arrestato."
}

alert() {
  osascript -e "display alert \"Spokkio\" message \"$1\"" >/dev/null 2>&1
}

stop_previous_instance() {
  local previous
  previous="$(cat "$PID_FILE" 2>/dev/null)"
  if [[ -n "$previous" && "$previous" != "$$" ]] && kill -0 "$previous" 2>/dev/null; then
    log "Trovata un'istanza precedente ancora attiva (PID $previous): la chiudo prima di ripartire."
    "$ROOT_DIR/scripts/spokkio-stop.sh" >/dev/null 2>&1
  fi
  echo "$$" > "$PID_FILE"
}

# Si allinea da solo al branch remoto, ma solo con un fast-forward pulito. Se
# l'aggiornamento riesce riparte dall'inizio con la versione nuova di questo
# script (exec mantiene lo stesso PID, quindi il PID file resta valido).
auto_update() {
  [[ -n "${SPOKKIO_JUST_UPDATED:-}" ]] && return
  git -C "$ROOT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return

  local branch local_rev remote_rev dirty
  branch="$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  if [[ -z "$branch" || "$branch" == "HEAD" ]] || ! git -C "$ROOT_DIR" fetch origin "$branch" --quiet 2>>"$LOG_FILE"; then
    log "Controllo aggiornamenti non riuscito (probabilmente offline): continuo con la versione attuale."
    return
  fi

  local_rev="$(git -C "$ROOT_DIR" rev-parse HEAD 2>/dev/null)"
  remote_rev="$(git -C "$ROOT_DIR" rev-parse "origin/$branch" 2>/dev/null)"
  [[ -z "$remote_rev" || "$local_rev" == "$remote_rev" ]] && return

  # pnpm-lock.yaml può essere riscritto da "pnpm install" con una versione di
  # pnpm diversa: non è una modifica dell'utente e non deve bloccare per
  # sempre gli aggiornamenti, quindi lo riportiamo alla versione del repository.
  if git -C "$ROOT_DIR" status --porcelain -- pnpm-lock.yaml | grep -q .; then
    git -C "$ROOT_DIR" checkout -- pnpm-lock.yaml 2>>"$LOG_FILE"
  fi
  dirty="$(git -C "$ROOT_DIR" status --porcelain 2>/dev/null)"
  if [[ -n "$dirty" ]]; then
    log "Aggiornamento disponibile ma ci sono modifiche locali non salvate, lo salto. File modificati:"
    printf "%s\n" "$dirty" >>"$LOG_FILE"
    return
  fi

  log "Aggiornamento disponibile: scarico l'ultima versione di Spokkio..."
  if git -C "$ROOT_DIR" merge --ff-only "origin/$branch" >>"$LOG_FILE" 2>&1; then
    log "Spokkio aggiornato a $(git -C "$ROOT_DIR" rev-parse --short HEAD), riparto con la nuova versione."
    export SPOKKIO_JUST_UPDATED=1
    exec "$ROOT_DIR/scripts/spokkio-run.sh"
  fi
  log "Aggiornamento saltato: impossibile avanzare in fast-forward (storia divergente)."
}

start_postgres() {
  if ! pg_isready -q 2>/dev/null; then
    log "Avvio PostgreSQL..."
    remove_stale_postgres_lock
    brew services start postgresql@16 >>"$LOG_FILE" 2>&1
    wait_for_postgres 20 || {
      # Un servizio rimasto "started" ma morto non riparte con start.
      log "PostgreSQL non risponde: provo a riavviarlo."
      remove_stale_postgres_lock
      brew services restart postgresql@16 >>"$LOG_FILE" 2>&1
      wait_for_postgres 20
    }
  fi
  if ! pg_isready -q 2>/dev/null; then
    local pg_log
    pg_log="$(brew --prefix 2>/dev/null)/var/log/postgresql@16.log"
    log "ERRORE: PostgreSQL non risponde. Ultime righe del suo log ($pg_log):"
    tail -15 "$pg_log" 2>/dev/null | tee -a "$LOG_FILE"
    if df -k "$HOME" 2>/dev/null | awk 'NR==2 { exit ($4 < 1048576) ? 0 : 1 }'; then
      log "Il disco è quasi pieno (meno di 1 GB libero): libera spazio e riapri Spokkio."
    fi
    alert "Il database di Spokkio (PostgreSQL) non si è avviato. I dati non sono persi. Dettagli in ~/Library/Logs/Spokkio/spokkio.log"
    return 1
  fi
}

wait_for_postgres() {
  local _
  for _ in $(seq 1 "$1"); do
    pg_isready -q 2>/dev/null && return 0
    sleep 1
  done
  return 1
}

# Dopo uno spegnimento brusco (batteria scarica, riavvio forzato) Postgres
# lascia postmaster.pid e poi si rifiuta di partire credendo di essere già
# in esecuzione. Il file si toglie solo se il processo indicato non è
# davvero un Postgres vivo: i dati non vengono toccati.
remove_stale_postgres_lock() {
  local data_dir pid_file pid
  data_dir="$(brew --prefix 2>/dev/null)/var/postgresql@16"
  pid_file="$data_dir/postmaster.pid"
  [[ -f "$pid_file" ]] || return 0
  pid="$(head -1 "$pid_file" 2>/dev/null)"
  if [[ -n "$pid" ]] && ps -p "$pid" -o comm= 2>/dev/null | grep -q postgres; then
    return 0
  fi
  log "Rimuovo il blocco rimasto da uno spegnimento brusco ($pid_file)."
  rm -f "$pid_file"
}

# Un dump al giorno, prima di qualunque modifica allo schema (il passo dopo
# esegue "prisma db push", che può arrivare da un aggiornamento appena
# scaricato). Tiene gli ultimi 14.
backup_database() {
  local backup_dir="$STATE_DIR/backups" today db_url
  mkdir -p "$backup_dir"
  today="$backup_dir/spokkio-$(date +%Y%m%d).sql.gz"
  [[ -f "$today" ]] && return

  db_url="$(grep '^DATABASE_URL=' "$ROOT_DIR/apps/api/.env" 2>/dev/null | cut -d '=' -f2- | tr -d '"')"
  db_url="${db_url%%\?*}" # pg_dump non conosce il parametro "schema" che Prisma aggiunge
  if [[ -n "$db_url" ]] && pg_dump "$db_url" 2>>"$LOG_FILE" | gzip > "$today.tmp"; then
    mv "$today.tmp" "$today"
    log "Backup del database salvato in $today"
    ls -1t "$backup_dir"/spokkio-*.sql.gz 2>/dev/null | tail -n +15 | xargs rm -f
  else
    rm -f "$today.tmp"
    log "ATTENZIONE: backup del database non riuscito (continuo comunque l'avvio)."
  fi
}

# Le build pesanti girano solo se mancano o se il codice (incluso il pacchetto
# condiviso) è cambiato dopo l'ultima compilazione.
needs_build() {
  local marker="$1" src="$2"
  [[ ! -e "$marker" ]] && return 0
  [[ -n "$(find "$src" "$ROOT_DIR/packages/shared/src" -newer "$marker" -print -quit 2>/dev/null)" ]]
}

build() {
  cd "$ROOT_DIR" || return 1
  log "Allineo dipendenze, pacchetto condiviso e schema del database..."
  # --frozen-lockfile non riscrive pnpm-lock.yaml; se fallisce (lockfile non
  # allineato) si ripiega su un install normale.
  pnpm install --frozen-lockfile >>"$LOG_FILE" 2>&1 || pnpm install >>"$LOG_FILE" 2>&1
  pnpm --filter @spokkio/shared build >>"$LOG_FILE" 2>&1
  pnpm --filter @spokkio/api exec prisma generate >>"$LOG_FILE" 2>&1
  # "db push" invece delle migrazioni: aggiunge le colonne nuove preservando
  # i dati già presenti in locale.
  pnpm --filter @spokkio/api exec prisma db push --skip-generate >>"$LOG_FILE" 2>&1

  if needs_build "$ROOT_DIR/apps/api/dist/main.js" "$ROOT_DIR/apps/api/src"; then
    log "Compilo l'API (può richiedere un minuto)..."
    pnpm --filter @spokkio/api build >>"$LOG_FILE" 2>&1 || { alert "Compilazione dell'API fallita. Dettagli in ~/Library/Logs/Spokkio/spokkio.log"; return 1; }
  fi
  if needs_build "$ROOT_DIR/apps/web/.next/BUILD_ID" "$ROOT_DIR/apps/web/src"; then
    log "Compilo l'interfaccia (può richiedere qualche minuto)..."
    pnpm --filter @spokkio/web build >>"$LOG_FILE" 2>&1 || { alert "Compilazione dell'interfaccia fallita. Dettagli in ~/Library/Logs/Spokkio/spokkio.log"; return 1; }
  fi
}

# Avvia ngrok sul dominio di PUBLIC_BASE_URL, così Meta può mandare a Spokkio
# consegne, letture e risposte. Se ngrok manca o fallisce Spokkio parte lo
# stesso: si perdono solo gli eventi del webhook.
start_ngrok() {
  local env_file="$ROOT_DIR/apps/api/.env" url
  url="$(grep -E '^[[:space:]]*PUBLIC_BASE_URL[[:space:]]*=' "$env_file" 2>/dev/null | tail -1 | sed -E 's/^[^=]*=//; s/^[[:space:]"]*//; s/[[:space:]"\/]*$//')"
  NGROK_DOMAIN="${url#https://}"
  if [[ "$NGROK_DOMAIN" != *ngrok* ]]; then NGROK_DOMAIN=""; return 0; fi
  if ! command -v ngrok >/dev/null 2>&1; then
    log "ngrok non installato: il webhook non riceverà eventi (brew install ngrok)."
    alert "ngrok non è installato: letture e risposte non arriveranno. Installalo dal Terminale con: brew install ngrok"
    NGROK_DOMAIN=""
    return 0
  fi
  if ngrok_tunnel_active; then
    log "ngrok già attivo su $NGROK_DOMAIN."
    return 0
  fi

  # Il piano gratuito di ngrok permette una sola sessione alla volta: un ngrok
  # rimasto aperto (avvio precedente, script di controllo, Terminale) fa
  # fallire quello nuovo con ERR_NGROK_108.
  local stale
  stale="$(pgrep -x ngrok 2>/dev/null | tr '\n' ' ')"
  if [[ -n "${stale// /}" ]]; then
    log "Chiudo un ngrok rimasto aperto (PID $stale) per poter avviare quello di Spokkio."
    kill $stale 2>/dev/null
    sleep 2
  fi

  log "Avvio ngrok su $NGROK_DOMAIN ($(ngrok version 2>/dev/null))"
  local log_start
  log_start="$(wc -l < "$LOG_FILE" | tr -d ' ')"
  ngrok http --url="$NGROK_DOMAIN" 3001 --log=stdout >>"$LOG_FILE" 2>&1 &
  NGROK_PID=$!

  # Subito dopo l'accensione del Mac la rete può metterci un po': fino a 30 s.
  local _
  for _ in $(seq 1 30); do
    ngrok_tunnel_active && { log "ngrok attivo su $NGROK_DOMAIN."; return 0; }
    kill -0 "$NGROK_PID" 2>/dev/null || break
    sleep 1
  done

  if kill -0 "$NGROK_PID" 2>/dev/null; then
    # Ancora in avvio (rete lenta): il controllo periodico lo terrà d'occhio.
    log "ngrok non ancora collegato dopo 30 secondi: continuo a controllare."
    return 0
  fi
  ngrok_failed "$log_start"
}

ngrok_tunnel_active() {
  curl -s --max-time 2 http://127.0.0.1:4040/api/tunnels | grep -q "$NGROK_DOMAIN"
}

# Legge dal log l'errore scritto da ngrok e lo traduce in cosa fare.
ngrok_failed() {
  local log_start="$1" output code advice
  output="$(tail -n +"$((log_start + 1))" "$LOG_FILE" 2>/dev/null)"
  code="$(echo "$output" | grep -Eo 'ERR_NGROK_[0-9]+' | tail -1)"
  case "$code" in
    ERR_NGROK_105|ERR_NGROK_107)
      advice="il codice di accesso (authtoken) di ngrok non è valido, forse perché l'hai rigenerato. Dal Terminale: ngrok config add-authtoken IL-TUO-TOKEN (lo trovi su dashboard.ngrok.com)." ;;
    ERR_NGROK_108)
      advice="c'è già un altro ngrok collegato al tuo account (su un altro computer o in un Terminale). Chiudilo e riapri Spokkio." ;;
    ERR_NGROK_120|ERR_NGROK_121)
      advice="la versione di ngrok è troppo vecchia. Dal Terminale: brew upgrade ngrok (oppure: ngrok update), poi riapri Spokkio." ;;
    ERR_NGROK_334)
      advice="il dominio $NGROK_DOMAIN risulta già in uso da un'altra sessione ngrok. Chiudi gli altri ngrok aperti oppure aspetta un paio di minuti e riapri Spokkio." ;;
    ERR_NGROK_313|ERR_NGROK_320|ERR_NGROK_15002)
      advice="il dominio $NGROK_DOMAIN non risulta del tuo account ngrok. Controlla il dominio su dashboard.ngrok.com e PUBLIC_BASE_URL in apps/api/.env." ;;
    *)
      advice="$(echo "$output" | grep -iE 'err|fail|error' | tail -1 | cut -c1-200)"
      [[ -z "$advice" ]] && advice="causa non indicata da ngrok (controlla la connessione a internet)." ;;
  esac
  log "ATTENZIONE: ngrok non è partito ${code:+($code)}: $advice"
  if [[ "$NGROK_ALERTED" != 1 ]]; then
    NGROK_ALERTED=1
    # In background: l'avviso non deve bloccare l'avvio di Spokkio.
    alert "ngrok non è partito${code:+ ($code)}: $advice Spokkio funziona, ma letture e risposte non arriveranno finché ngrok non è attivo." &
  fi
}

# Chiamata dal ciclo principale: se ngrok si è chiuso (rete persa, Mac in
# stop) lo riavvia, senza ripetere l'avviso a ogni tentativo.
check_ngrok() {
  [[ -n "$NGROK_DOMAIN" ]] || return 0
  ngrok_tunnel_active && return 0
  if [[ -n "$NGROK_PID" ]] && kill -0 "$NGROK_PID" 2>/dev/null; then return 0; fi
  log "ngrok non è attivo: provo a riavviarlo."
  start_ngrok
}

wait_for() {
  local url="$1"
  for _ in $(seq 1 60); do
    curl -s -o /dev/null "$url" && return 0
    sleep 1
  done
  return 1
}

main() {
  trap cleanup EXIT
  trap 'cleanup; exit 0' INT TERM HUP

  stop_previous_instance
  log "Avvio Spokkio da $ROOT_DIR"
  auto_update
  start_postgres || exit 1
  backup_database
  build || exit 1

  if ! free_spokkio_port 3001 || ! free_spokkio_port 3000; then
    alert "Le porte 3000 o 3001 sono occupate da un altro programma. Chiudilo e riapri Spokkio (dettagli nel log)."
    exit 1
  fi

  log "Avvio API su :3001"
  cd "$ROOT_DIR/apps/api" || exit 1
  node dist/main.js >>"$LOG_FILE" 2>&1 &
  API_PID=$!
  wait_for "http://localhost:3001/api/v1/auth/login"

  start_ngrok

  log "Avvio interfaccia su :3000"
  cd "$ROOT_DIR/apps/web" || exit 1
  pnpm exec next start -p 3000 >>"$LOG_FILE" 2>&1 &
  WEB_PID=$!
  wait_for "http://localhost:3000"

  log "Spokkio pronto: http://localhost:3000"
  open "http://localhost:3000"

  # Con il Mac in stop Meta non riesce a consegnare letture e risposte al
  # webhook. Finché Spokkio è aperto il Mac non va in stop da solo (lo
  # schermo può spegnersi); caffeinate termina insieme a questo script.
  if command -v caffeinate >/dev/null 2>&1; then
    caffeinate -i -s -w $$ >/dev/null 2>&1 &
    log "Stop automatico del Mac sospeso finché Spokkio è aperto."
  fi

  # Resta attivo finché API e interfaccia girano entrambe. Se una delle due si
  # ferma da sola lo segnaliamo e chiudiamo tutto, invece di lasciare un'app
  # aperta a metà. (Niente "wait -n": la bash di macOS è la 3.2.)
  local tick=0
  while kill -0 "$API_PID" 2>/dev/null && kill -0 "$WEB_PID" 2>/dev/null; do
    sleep 2
    tick=$((tick + 1))
    # Ogni minuto circa controlla che ngrok sia ancora collegato.
    if (( tick % 30 == 0 )); then check_ngrok; fi
  done
  log "ERRORE: l'API o l'interfaccia si sono fermate inaspettatamente."
  alert "Spokkio si è fermato inaspettatamente. Dettagli in ~/Library/Logs/Spokkio/spokkio.log"
  exit 1
}

main "$@"; exit $?

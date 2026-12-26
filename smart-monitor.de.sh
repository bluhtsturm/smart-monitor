#!/usr/bin/env bash
#
# smart-monitor.de.sh — Interaktiver SMART- und Selbsttest-Checker
#
# Prüft Datenträger (SATA, NVMe, SAS/SCSI, USB) mit smartctl, startet kurze
# oder erweiterte Selbsttests, zeigt den Fortschritt mit Fortschrittsbalken
# und Restzeitschätzung an und fasst den Zustand in verständlicher Sprache
# zusammen.
#
# Benötigt: bash, smartmontools (smartctl), util-linux (lsblk), root-Rechte
#
# Verhalten:
#   - listet alle Datenträger über lsblk auf (Parsing per Regex, kein eval)
#   - erkennt den Transport (nvme / sata / usb / scsi / sonstiges)
#   - ermittelt automatisch die passenden -d-Argumente für smartctl
#   - nutzt bei NVMe den Controller-Knoten (/dev/nvme0 statt /dev/nvme0n1)
#   - hängt sich an einen bereits laufenden Selbsttest an, statt ihn zu stören
#
# Exitcodes:
#   0 = unauffällig / reine Anzeige
#   1 = auffällig oder stark abgenutzt
#   2 = kritisch (SMART FAILED)
#   3 = Nutzungsfehler / fehlende Voraussetzungen / Auftrag nicht ausgeführt
#
# Lizenz: MIT

set -u
set -o pipefail
export LC_ALL=C

PROGNAME="${0##*/}"
VERSION="1.2.1"

# --- Konstanten --------------------------------------------------------------

POLL_INTERVAL=10        # Sekunden zwischen zwei Fortschrittsabfragen
STARTUP_INTERVAL=3      # Abfrageintervall, solange der Test noch anläuft
START_GRACE=20          # Sekunden, die auf das Anlaufen des Tests gewartet wird
MAX_POLL_ERRORS=6       # so viele unlesbare Abfragen in Folge beenden die Anzeige
BAR_WIDTH=30            # Breite des Fortschrittsbalkens

# Größte Zahl, die wir in bash-Arithmetik gefahrlos benutzen (int64-sicher).
NUM_MAX=999999999999999999

EXIT_OK=0
EXIT_WARN=1
EXIT_CRIT=2
EXIT_USAGE=3

# --- Globale Zustände --------------------------------------------------------

RESULT_CODE=$EXIT_OK
ACTION_FAILED=0         # 1 = der Auftrag selbst (Test, Abbruch, Anzeige) misslang
WATCH_ABORT=0

# Ergebnis und Log des gerade beobachteten Selbsttests, für die Zusammenfassung.
TEST_RESULT=""
TEST_LOG=""

OPT_DEVICE=""
OPT_ACTION=""

SMARTCTL_BIN=""
SMART_TARGET=""
SMART_INFO=""
declare -a SMART_ARGS=()

declare -a DISK_DEV=()
declare -a DISK_SIZE=()
declare -a DISK_MODEL=()
declare -a DISK_TRAN=()

sel_dev=""
sel_size=""
sel_model=""
sel_tran=""
sel_proto=""
sel_family=""

# --- Ausgabe-Helfer ----------------------------------------------------------

err()  { printf 'Fehler: %s\n' "$*" >&2; }
info() { printf '%s\n' "$*"; }
warn() { printf 'Hinweis: %s\n' "$*"; }

usage() {
  cat <<EOF
$PROGNAME $VERSION — SMART-Zustand und Selbsttests für Datenträger

Aufruf:
  sudo $PROGNAME [Optionen]

Optionen:
  -d, --device GERÄT   Datenträger direkt wählen (z. B. /dev/sda, /dev/nvme0n1)
  -a, --action N       Aktion direkt wählen:
                         1 = komplette SMART-Daten anzeigen
                         2 = kurzer Selbsttest
                         3 = erweiterter Selbsttest
                         4 = nur Zusammenfassung (ohne Test)
                         5 = laufenden Selbsttest abbrechen
  -h, --help           Diese Hilfe anzeigen
  -V, --version        Version anzeigen

Werden -d und -a gemeinsam angegeben, läuft das Skript ohne Rückfragen und
eignet sich damit für Cronjobs oder Skripte.

Exitcodes:
  0  unauffällig oder reine Anzeige
  1  auffällig / stark abgenutzt
  2  kritisch (SMART FAILED)
  3  Nutzungsfehler, fehlende Voraussetzungen oder Auftrag nicht ausgeführt
     (z. B. Selbsttest nicht gestartet, abgebrochen oder ohne Ergebnis)

Beispiele:
  sudo $PROGNAME
  sudo $PROGNAME -d /dev/sda -a 4
  sudo $PROGNAME --device /dev/nvme0n1 --action 2
EOF
}

# Hebt den Ergebniscode an, senkt ihn aber nie ab.
escalate() {
  local code="$1"
  if (( code > RESULT_CODE )); then
    RESULT_CODE=$code
  fi
  return 0
}

# --- Allgemeine Helfer -------------------------------------------------------

is_int() { [[ ${1-} =~ ^[0-9]+$ ]]; }

lower() { printf '%s' "${1-}" | tr '[:upper:]' '[:lower:]'; }

trim() {
  local s="${1-}"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Entfernt führende Nullen, damit (( )) den Wert nicht als Oktalzahl liest.
strip_zeros() {
  local s="${1-}"
  while [[ ${#s} -gt 1 && ${s:0:1} == "0" ]]; do
    s="${s:1}"
  done
  printf '%s' "$s"
}

# Wandelt smartctl-Werte in eine reine Dezimalzahl um.
# Beherrscht Hex ("0x04"), Einheiten ("35 Celsius"), Prozent ("5%")
# und Tausendertrenner ("1,234"). Gibt bei Unlesbarkeit einen leeren String aus.
num_value() {
  local v="${1-}" hex n
  v="${v//[[:space:],]/}"

  if [[ $v =~ ^0[xX]([0-9a-fA-F]+)$ ]]; then
    hex="$(strip_zeros "${BASH_REMATCH[1]}")"
    if (( ${#hex} > 15 )); then
      printf '%s' "$NUM_MAX"
    else
      printf '%d' "$((16#$hex))"
    fi
    return 0
  fi

  n=$(grep -oE '[0-9]+' <<<"$v" | head -n1 || true)
  [[ -n ${n:-} ]] || { printf ''; return 0; }

  n="$(strip_zeros "$n")"
  # Sehr große Rohwerte würden die 64-Bit-Arithmetik überlaufen lassen und
  # könnten dadurch negativ werden. Wir deckeln sie stattdessen.
  if (( ${#n} > 18 )); then
    printf '%s' "$NUM_MAX"
  else
    printf '%s' "$n"
  fi
}

# Zahl aus $1 holen, bei Unlesbarkeit $2 (Default 0) liefern.
num_or() {
  local n
  n="$(num_value "${1-}")"
  if is_int "$n"; then
    printf '%s' "$n"
  else
    printf '%s' "${2:-0}"
  fi
}

human_duration() {
  local s=${1:-0}
  if ! is_int "$s"; then
    printf '-'
    return 0
  fi

  local h=$((s / 3600))
  local m=$(((s % 3600) / 60))
  local sec=$((s % 60))

  if (( h > 0 )); then
    printf '%dh %02dm %02ds' "$h" "$m" "$sec"
  elif (( m > 0 )); then
    printf '%dm %02ds' "$m" "$sec"
  else
    printf '%ds' "$sec"
  fi
}

bar_for_percent() {
  local pct=${1:-0}
  local width=${2:-30}
  local bar="" i filled empty

  is_int "$pct" || pct=0
  (( pct < 0   )) && pct=0
  (( pct > 100 )) && pct=100

  filled=$(( pct * width / 100 ))
  empty=$(( width - filled ))

  for (( i = 0; i < filled; i++ )); do bar+='#'; done
  for (( i = 0; i < empty;  i++ )); do bar+='-'; done

  printf '[%s]' "$bar"
}

# --- smartctl-Anbindung ------------------------------------------------------

# smartctl liefert eine Bitmaske zurück, keinen klassischen Erfolgsstatus:
#   Bit 0 = Kommandozeile fehlerhaft
#   Bit 1 = Gerät konnte nicht geöffnet werden
#   Bit 2 = einzelnes SMART-Kommando fehlgeschlagen
#   Bit 3..7 = Zustandsbefunde (DISK FAILING, Fehlerlog-Einträge usw.)
# Der Wert wird unverändert durchgereicht, weil seine Bedeutung vom Aufruf
# abhängt: Beim Lesen ist Bit 2 meist harmlos (ein optionales Log fehlt), beim
# Starten oder Abbrechen eines Tests heißt es, dass das Kommando scheiterte.
smart_exec() {
  local out rc
  out="$("$@" 2>&1)"
  rc=$?
  [[ -n $out ]] && printf '%s\n' "$out"
  return "$rc"
}

# Bit 0 und Bit 1 heißen: Das Gerät hat gar nicht geantwortet.
smart_reached() { (( ($1 & 3) == 0 )); }

# Hat das Laufwerk ein Start- oder Abbruchkommando angenommen?
# $1 = Rückgabewert, $2 = Ausgabe, $3 = Regex der Erfolgsmeldung
#
# Der Rückgabewert allein reicht nicht. Kündigt ein ATA-Laufwerk keine
# Selbsttests an, setzt smartctl Bit 2 und startet den Test trotzdem. Umgekehrt
# stehen fehlende NVMe-Selbsttests und abgeschaltetes SMART nur im Text, bei
# Rückgabewert 0.
command_accepted() {
  local rc="$1" out="$2" success="$3"
  grep -qiE "$success" <<<"$out" && return 0
  (( (rc & 7) == 0 )) || return 1
  ! grep -qiE 'not supported|SMART Disabled' <<<"$out"
}

# NVMe-Namespace auf den Controller-Knoten abbilden:
# /dev/nvme0n1 -> /dev/nvme0
smart_target() {
  local dev="$1"
  case "$dev" in
    /dev/nvme*n[0-9]*) printf '%s' "${dev%%n[0-9]*}" ;;
    *)                 printf '%s' "$dev" ;;
  esac
}

# Ermittelt einmalig Ziel und -d-Argumente für das gewählte Gerät.
# Setzt die globalen Variablen SMART_TARGET, SMART_ARGS und SMART_INFO.
#
# "-d sat,12" steht bewusst vor "-d scsi": SCSI-Zugriff klappt bei fast jedem
# USB-Gehäuse, liefert aber keine ATA-Werte. Dahinter käme sat,12 nie zum Zug.
resolve_smart_access() {
  local dev="$1" try out
  local -a candidates=("" "-d sat" "-d sat,12" "-d nvme" "-d scsi" "-d ata")
  local -a extra=()

  SMART_TARGET="$(smart_target "$dev")"
  SMART_ARGS=()
  SMART_INFO=""

  for try in "${candidates[@]}"; do
    extra=()
    [[ -n $try ]] && read -r -a extra <<<"$try"

    if (( ${#extra[@]} > 0 )); then
      out="$(smart_exec "$SMARTCTL_BIN" "${extra[@]}" -i "$SMART_TARGET" 2>&1)"
      smart_reached $? || continue
      SMART_ARGS=("${extra[@]}")
    else
      out="$(smart_exec "$SMARTCTL_BIN" -i "$SMART_TARGET" 2>&1)"
      smart_reached $? || continue
      SMART_ARGS=()
    fi
    SMART_INFO="$out"
    return 0
  done

  return 1
}

# Ruft smartctl für das aufgelöste Gerät auf.
smartctl_dev() {
  if (( ${#SMART_ARGS[@]} > 0 )); then
    smart_exec "$SMARTCTL_BIN" "${SMART_ARGS[@]}" "$@" "$SMART_TARGET"
  else
    smart_exec "$SMARTCTL_BIN" "$@" "$SMART_TARGET"
  fi
}

# Transport-Einordnung anhand von Gerätename und lsblk-TRAN.
device_proto() {
  local dev="$1" tran
  tran="$(lower "${2-}")"

  case "$dev" in
    /dev/nvme*) printf 'nvme'; return 0 ;;
  esac

  case "$tran" in
    sata|ata|""|"-")   printf 'sata' ;;
    usb)               printf 'usb' ;;
    sas|scsi|iscsi|fc) printf 'scsi' ;;
    virtio|mmc)        printf 'other' ;;
    *)                 printf 'sata' ;;
  esac
}

# Für Fortschritt und Attributauswertung gibt es drei Parser-Familien.
parser_family() {
  case "$1" in
    nvme) printf 'nvme' ;;
    scsi) printf 'scsi' ;;
    *)    printf 'ata' ;;
  esac
}

# Bestimmt die Parser-Familie aus der Antwort von "smartctl -i".
# Das ist verlässlicher als Gerätename und lsblk-TRAN: eine NVMe-SSD in einem
# USB-Gehäuse oder eine SAS-Platte ohne TRAN-Angabe würde sonst mit dem
# falschen Parser ausgewertet. Nur wenn die Ausgabe nichts hergibt, entscheidet
# der Transport.
detect_family() {
  local info="$1" proto="$2"

  if grep -qE '^(NVMe Version|Model Number):' <<<"$info"; then
    printf 'nvme'
  elif grep -qE '^(Device Model|ATA Version is|SATA Version is):' <<<"$info"; then
    printf 'ata'
  elif grep -qE '^(Vendor|Product):' <<<"$info"; then
    printf 'scsi'
  else
    parser_family "$proto"
  fi
}

# --- Voraussetzungen ---------------------------------------------------------

check_requirements() {
  local candidate

  if (( EUID != 0 )); then
    err "SMART-Zugriff benötigt root-Rechte. Bitte mit sudo starten."
    exit $EXIT_USAGE
  fi

  for candidate in "$(command -v smartctl 2>/dev/null || true)" \
                   /usr/sbin/smartctl /sbin/smartctl /usr/local/sbin/smartctl; do
    if [[ -n ${candidate:-} && -x "$candidate" ]]; then
      SMARTCTL_BIN="$candidate"
      break
    fi
  done

  if [[ -z $SMARTCTL_BIN ]]; then
    err "smartctl wurde nicht gefunden. Bitte smartmontools installieren (z. B. apt install smartmontools)."
    exit $EXIT_USAGE
  fi

  if ! command -v lsblk >/dev/null 2>&1; then
    err "lsblk wurde nicht gefunden. Bitte util-linux installieren."
    exit $EXIT_USAGE
  fi
}

# --- Geräteauswahl -----------------------------------------------------------

# lsblk -P liefert KEY="VALUE"-Paare. Wir parsen sie per Regex statt per eval,
# damit Modellnamen aus der Firmware keinen Code ausführen können.
collect_disks() {
  local line rest dev size model tran
  local -A lsb=()

  DISK_DEV=(); DISK_SIZE=(); DISK_MODEL=(); DISK_TRAN=()

  while IFS= read -r line; do
    [[ -n $line ]] || continue

    lsb=()
    rest="$line"
    while [[ $rest =~ ([A-Z_]+)=\"([^\"]*)\"(.*) ]]; do
      lsb["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
      rest="${BASH_REMATCH[3]}"
    done

    [[ ${lsb[TYPE]:-} == "disk" ]] || continue
    [[ -n ${lsb[NAME]:-} ]] || continue
    # zram ist ein Laufwerk im Arbeitsspeicher, 0B meist ein leerer
    # Kartenleser. Beides hat kein SMART und würde die Liste nur verlängern.
    [[ ${lsb[NAME]} == zram* || ${lsb[SIZE]:-} == "0B" ]] && continue

    dev="/dev/${lsb[NAME]}"
    size="${lsb[SIZE]:-}"
    model="${lsb[MODEL]:-}"
    tran="${lsb[TRAN]:-}"

    [[ -z $model ]] && model="Unbekanntes Modell"
    [[ -z $tran  ]] && tran="-"

    DISK_DEV+=("$dev")
    DISK_SIZE+=("$size")
    DISK_MODEL+=("$model")
    DISK_TRAN+=("$tran")
  done < <(lsblk -dn -P -o NAME,SIZE,MODEL,TRAN,TYPE 2>/dev/null)
}

print_disks() {
  local i
  echo
  info "Verfügbare Datenträger:"
  echo
  for i in "${!DISK_DEV[@]}"; do
    printf '  %d) %-12s %-32.32s %-8s %s\n' \
      "$(( i + 1 ))" "${DISK_SIZE[$i]}" "${DISK_MODEL[$i]}" "${DISK_TRAN[$i]}" "${DISK_DEV[$i]}"
  done
  echo
}

# Übernimmt Modell/Größe aus der lsblk-Liste, falls das Gerät dort vorkommt.
adopt_metadata() {
  local dev="$1" i
  sel_size="-"
  sel_model="Unbekanntes Modell"
  sel_tran="-"

  for i in "${!DISK_DEV[@]}"; do
    if [[ ${DISK_DEV[$i]} == "$dev" ]]; then
      sel_size="${DISK_SIZE[$i]}"
      sel_model="${DISK_MODEL[$i]}"
      sel_tran="${DISK_TRAN[$i]}"
      return 0
    fi
  done
  return 0
}

select_device() {
  local selected

  collect_disks

  if [[ -n $OPT_DEVICE ]]; then
    if [[ ! -b $OPT_DEVICE && ! -c $OPT_DEVICE ]]; then
      err "$OPT_DEVICE ist kein vorhandenes Blockgerät."
      exit $EXIT_USAGE
    fi
    # Symlinks wie /dev/disk/by-id/... auflösen. Sonst passen weder die
    # lsblk-Daten noch die Zuordnung zum NVMe-Controller-Knoten.
    sel_dev="$(readlink -f -- "$OPT_DEVICE" 2>/dev/null || true)"
    [[ -n $sel_dev ]] || sel_dev="$OPT_DEVICE"
    adopt_metadata "$sel_dev"
    return 0
  fi

  if (( ${#DISK_DEV[@]} == 0 )); then
    err "Keine Datenträger gefunden."
    exit $EXIT_USAGE
  fi

  print_disks

  if (( ${#DISK_DEV[@]} == 1 )); then
    selected=1
    info "Nur ein Datenträger vorhanden, wird automatisch gewählt."
  else
    while true; do
      read -rp "Nummer des Datenträgers auswählen: " selected || {
        echo; err "Abbruch (keine Eingabe)."; exit $EXIT_USAGE
      }
      if is_int "$selected" && (( selected >= 1 && selected <= ${#DISK_DEV[@]} )); then
        break
      fi
      echo "Ungültige Auswahl."
    done
  fi

  sel_dev="${DISK_DEV[$(( selected - 1 ))]}"
  adopt_metadata "$sel_dev"
}

select_action() {
  if [[ -n $OPT_ACTION ]]; then
    return 0
  fi

  info "Was soll gemacht werden?"
  info "  1) komplette SMART-Daten anzeigen"
  info "  2) kurzer Selbsttest"
  info "  3) erweiterter Selbsttest"
  info "  4) nur Zusammenfassung (ohne Test)"
  info "  5) laufenden Selbsttest abbrechen"
  echo

  while true; do
    read -rp "Auswahl (1/2/3/4/5): " OPT_ACTION || {
      echo; err "Abbruch (keine Eingabe)."; exit $EXIT_USAGE
    }
    case "$OPT_ACTION" in
      1|2|3|4|5) break ;;
      *) echo "Ungültige Auswahl." ;;
    esac
  done
}

# --- Selbsttest-Unterstützung ------------------------------------------------

selftest_supported() {
  local family="$1" out

  case "$family" in
    nvme)
      # Bei NVMe steht die Self-Test-Fähigkeit je nach smartctl-Version in
      # der Capabilities- oder in der Info-Ausgabe.
      out="$(smartctl_dev -c 2>/dev/null || true)"
      out+=$'\n'"$(smartctl_dev -i 2>/dev/null || true)"
      grep -qiE 'Self[-_ ]?Test' <<<"$out"
      ;;
    scsi)
      # SCSI kennt keine Capabilities-Ausgabe. Fehlt das Selbsttest-Log,
      # fehlen in aller Regel auch die Selbsttests.
      out="$(smartctl_dev -l selftest 2>/dev/null || true)"
      ! grep -qiE 'does not support Self[- ]?Test' <<<"$out"
      ;;
    *)
      out="$(smartctl_dev -c 2>/dev/null || true)"
      grep -qiE 'Short self-test routine' <<<"$out"
      ;;
  esac
}

# --- Fortschritt / Testdauer -------------------------------------------------

# Achtung: smartctl bricht die Zeile zwischen Testnamen und Polling-Zeit um:
#   Short self-test routine
#   recommended polling time:        (   2) minutes.
# Ein Grep auf die zusammenhängende Phrase findet daher nie etwas.
recommended_minutes() {
  local mode="$1" family="$2" out key val

  if [[ $family == "scsi" ]]; then
    # SCSI nennt nur die Dauer des erweiterten Tests, in Sekunden und im
    # Selbsttest-Log: "Long (extended) Self-test duration: 6000 seconds".
    [[ $mode == "long" ]] || { printf ''; return 0; }
    out="$(smartctl_dev -l selftest 2>/dev/null || true)"
    val=$(grep -oiE 'Long \(extended\).*duration:[[:space:]]*[0-9]+' <<<"$out" \
          | grep -oE '[0-9]+$' | head -n1 || true)
    is_int "$val" && printf '%s' "$(( (val + 59) / 60 ))"
    return 0
  fi

  out="$(smartctl_dev -c 2>/dev/null || true)"

  case "$mode" in
    short) key='Short self-test routine' ;;
    long)  key='Extended self-test routine' ;;
    *)     printf ''; return 0 ;;
  esac

  val=$(awk -v k="$key" '
    index($0, k) { found = 1 }
    found && /[Rr]ecommended polling time/ {
      if (match($0, /\([[:space:]]*[0-9]+\)/)) {
        s = substr($0, RSTART, RLENGTH)
        gsub(/[^0-9]/, "", s)
        print s
        exit
      }
    }' <<<"$out" || true)

  printf '%s' "${val:-}"
}

# Laufzustand und Fortschritt werden aus EINER smartctl-Abfrage gewonnen.
# Zwei getrennte Aufrufe pro Durchlauf würden Festplatten unnötig oft
# aufwecken und die Abfrage verdoppeln.
#
# Wichtig: "Self-test execution status" und "completed" stehen auch dann in der
# Ausgabe, wenn nichts läuft; NVMe meldet im Ruhezustand ausdrücklich
# "No self-test in progress". Darauf darf keine Ja/Nein-Prüfung aufbauen.
#
# POLL_STATE kennt deshalb drei Werte:
#   running    = ein Test läuft
#   idle       = die Antwort belegt, dass kein Test läuft
#   unreadable = keine verwertbare Antwort. Das ist kein Leerlauf: Sonst sähe
#                ein Lesefehler aus wie ein beendeter Test.
# POLL_RESULT ist das Ergebnis des letzten Tests, soweit die Antwort es nennt
# (nur ATA; Werte wie bei selftest_line_status).
POLL_STATE="unreadable"
POLL_PCT=""
POLL_RESULT=""

poll_selftest_state() {
  local family="$1" out status rem pct code

  POLL_STATE="unreadable"
  POLL_PCT=""
  POLL_RESULT=""

  case "$family" in
    nvme)
      out="$(smartctl_dev -l selftest 2>/dev/null || true)"
      status="$(grep -iE 'Self-test status' <<<"$out" | head -n1 || true)"

      pct=$(grep -oiE '[0-9]+%[[:space:]]*completed' <<<"$status" \
            | grep -oE '[0-9]+' | head -n1 || true)
      is_int "$pct" && POLL_PCT="$pct"

      if grep -qiE 'no self-test in progress' <<<"$status"; then
        POLL_STATE="idle"
      elif grep -qiE 'in progress|[0-9]+%[[:space:]]*completed' <<<"$status"; then
        POLL_STATE="running"
      elif grep -qiE 'Self-tests not supported' <<<"$out"; then
        POLL_STATE="idle"
      fi
      ;;
    scsi)
      # SCSI/SAS: "-c" sagt hier nichts. Laufzustand und (je nach Laufwerk)
      # Fortschritt stehen im Selbsttest-Log; der laufende Test ist dort der
      # oberste Eintrag mit "Self test in progress ...".
      out="$(smartctl_dev -l selftest 2>/dev/null || true)"

      rem=$(grep -oE '[0-9]+% of test remaining' <<<"$out" | grep -oE '^[0-9]+' | head -n1 || true)
      is_int "$rem" && POLL_PCT=$(( 100 - rem ))

      if [[ -n $POLL_PCT ]] || grep -qiE 'in progress' <<<"$(last_selftest_line "$out")"; then
        POLL_STATE="running"
      elif selftest_log_readable "$out"; then
        POLL_STATE="idle"
      fi
      ;;
    *)
      out="$(smartctl_dev -c 2>/dev/null || true)"

      # Typisch: "90% of test remaining"
      rem=$(grep -oE '[0-9]+% of test remaining' <<<"$out" | grep -oE '^[0-9]+' | head -n1 || true)
      is_int "$rem" && POLL_PCT=$(( 100 - rem ))

      # "Self-test execution status:      ( 121)": Das obere Halbbyte ist der
      # Ausgang des letzten Tests, unabhängig vom Selbsttest-Log.
      code=$(grep -oiE 'Self-test execution status:[[:space:]]*\([[:space:]]*[0-9]+' <<<"$out" \
             | grep -oE '[0-9]+$' | head -n1 || true)

      if grep -qiE '% of test remaining|Self-test routine in progress' <<<"$out"; then
        POLL_STATE="running"
      elif is_int "$code"; then
        POLL_STATE="idle"
        case $(( code / 16 )) in
          0)           POLL_RESULT="ok" ;;
          1|2)         POLL_RESULT="aborted" ;;
          3|4|5|6|7|8) POLL_RESULT="failed" ;;
        esac
      elif grep -qiE 'General SMART Values' <<<"$out"; then
        # Lesbar, aber ohne Statuszeile: Das Laufwerk kennt keine Selbsttests.
        POLL_STATE="idle"
      fi
      ;;
  esac

  return 0
}

# Art eines bereits laufenden Tests (short / long), soweit das Selbsttest-Log
# ($1) das verrät. Ohne Treffer bleibt die Ausgabe leer.
running_test_mode() {
  local line
  line="$(grep -iE 'in progress' <<<"$1" | grep -viE 'no self-test in progress' | head -n1 || true)"
  case "$(lower "$line")" in
    *short*)           printf 'short' ;;
    *extended*|*long*) printf 'long' ;;
  esac
  return 0
}

# --- Restzeit aus gemessenem Fortschritt -------------------------------------
#
# Die Firmware meldet den Fortschritt in Stufen: ATA in 10-%-Schritten, NVMe in
# 1-%-Schritten. ATA meldet außerdem direkt nach dem Start schon
# "90% of test remaining". Rechnet man einfach "vergangene Zeit / Prozent"
# hoch, kommt bei einem mehrstündigen Test anfangs eine Restzeit von wenigen
# Minuten heraus, die dann bis zum nächsten Sprung immer weiter wächst.
#
# Gemessen wird deshalb nur zwischen Stufenwechseln: vom Startpunkt (Teststart,
# bei einem übernommenen Test der erste beobachtete Wechsel) bis zum jüngsten
# Wechsel. Zwischen zwei Wechseln zählt die Restzeit herunter, fällt aber nie
# unter den Wert, der beim Erreichen der nächsten Stufe gelten würde.
PROG_PREV=""
PROG_STEP=0
PROG_T0=""
PROG_P0=""
PROG_T1=""
PROG_P1=""

# $1 = gemeldeter Prozentwert, $2 = jetzt, $3 = Teststart (leer bei einem
# übernommenen Test, dessen Startzeitpunkt wir nicht kennen)
progress_track() {
  local pct="$1" now="$2" start="$3"

  if [[ -z $PROG_PREV ]]; then
    PROG_PREV=$pct
    if [[ -n $start ]]; then
      PROG_T0=$start
      PROG_P0=$pct
    fi
  elif (( pct > PROG_PREV )); then
    PROG_STEP=$(( pct - PROG_PREV ))
    PROG_PREV=$pct
    if [[ -z $PROG_T0 ]]; then
      PROG_T0=$now
      PROG_P0=$pct
    else
      PROG_T1=$now
      PROG_P1=$pct
    fi
  fi
  return 0
}

# Gibt die Restzeit in Sekunden aus, oder nichts, solange noch kein
# Stufenwechsel gemessen wurde.
progress_remaining() {
  local now="$1" span gained rem floor

  [[ -n $PROG_T1 ]] || return 0
  span=$(( PROG_T1 - PROG_T0 ))
  gained=$(( PROG_P1 - PROG_P0 ))
  (( span > 0 && gained > 0 )) || return 0

  rem=$(( (100 - PROG_P1) * span / gained - (now - PROG_T1) ))
  floor=$(( (100 - PROG_P1 - PROG_STEP) * span / gained ))
  (( rem < floor )) && rem=$floor
  (( rem < 0 )) && rem=0
  printf '%s' "$rem"
}

abort_selftest() {
  local family="$1" out rc

  echo
  poll_selftest_state "$family"
  case "$POLL_STATE" in
    running) ;;
    idle)
      info "Auf $SMART_TARGET läuft derzeit kein Selbsttest."
      return 0
      ;;
    *)
      err "Der Selbsttest-Status von $SMART_TARGET ist nicht lesbar. Es wurde kein Abbruch gesendet."
      ACTION_FAILED=1
      return 0
      ;;
  esac

  info "Laufender Selbsttest auf $SMART_TARGET wird abgebrochen ..."
  echo
  out="$(smartctl_dev -X)"
  rc=$?
  printf '%s\n' "$out"
  echo
  if command_accepted "$rc" "$out" 'aborted!|returned without error'; then
    info "Abbruch angefordert."
  else
    err "Der Abbruch konnte nicht durchgeführt werden."
    ACTION_FAILED=1
  fi
  return 0
}

# --- Selbsttest starten und beobachten ---------------------------------------

start_selftest() {
  local mode="$1" family="$2"
  local start_ts now elapsed pct remaining est_total est_min rem_txt
  local running=0 seen_running=0 attached=0 interval line last_pct=-1
  local is_tty=0 max_pct=0 idle_polls=0 track_start="" running_mode
  local out rc log rows base_rows base_ok=0 new_entry=0 poll_errors=0 result="unknown"

  [[ -t 1 ]] && is_tty=1

  echo
  printf 'Selbsttest (%s) auf %s\n' "$mode" "$SMART_TARGET"
  echo

  if ! selftest_supported "$family"; then
    warn "Das Laufwerk meldet keine Selbsttest-Unterstützung. Der Start wird trotzdem versucht."
    echo
  fi

  poll_selftest_state "$family"

  # Stand des Logs vor dem Test. Nur ein Eintrag, der danach neu ist, belegt den
  # Ausgang dieses Tests; sonst gälte das Ergebnis eines älteren.
  log="$(smartctl_dev -l selftest 2>/dev/null || true)"
  selftest_log_readable "$log" && base_ok=1
  base_rows="$(selftest_rows "$log")"

  if [[ $POLL_STATE == "running" ]]; then
    # Der laufende Test kann eine andere Art haben als die gewählte. Für die
    # Herstellerschätzung zählt die Art des laufenden Tests.
    running_mode="$(running_test_mode "$log")"
    [[ -n $running_mode ]] && mode="$running_mode"
    warn "Es läuft bereits ein Selbsttest ($mode). Es wird kein neuer gestartet, der laufende wird beobachtet."
    attached=1
    seen_running=1
    echo
  else
    out="$(smartctl_dev -t "$mode")"
    rc=$?
    printf '%s\n' "$out"
    if ! command_accepted "$rc" "$out" 'has begun'; then
      echo
      err "Der Test konnte nicht gestartet werden."
      ACTION_FAILED=1
      return 0
    fi
  fi

  start_ts=$(date +%s)
  est_min="$(recommended_minutes "$mode" "$family")"
  est_total=0
  is_int "$est_min" && est_total=$(( est_min * 60 ))
  (( attached )) || track_start=$start_ts

  PROG_PREV=""; PROG_STEP=0; PROG_T0=""; PROG_P0=""; PROG_T1=""; PROG_P1=""

  echo
  info "Fortschritt wird abgefragt. Strg+C beendet nur die Anzeige, der Test läuft weiter."
  echo

  WATCH_ABORT=0
  trap 'WATCH_ABORT=1' INT

  while true; do
    poll_selftest_state "$family"
    pct="$POLL_PCT"

    now=$(date +%s)
    elapsed=$(( now - start_ts ))

    running=0
    case "$POLL_STATE" in
      running) running=1; seen_running=1; idle_polls=0; poll_errors=0 ;;
      idle)    idle_polls=$(( idle_polls + 1 )); poll_errors=0 ;;
      *)       poll_errors=$(( poll_errors + 1 )) ;;
    esac

    line=""
    if (( running == 0 && seen_running == 1 )); then
      # Entweder ist der Test fertig, oder die Abfrage ist danebengegangen.
      # Die Anzeige bleibt stehen, bis die nächsten Abfragen das klären.
      :
    elif is_int "$pct"; then
      progress_track "$pct" "$now" "$track_start"

      remaining=""
      if (( pct >= 100 )); then
        remaining=0
      else
        remaining="$(progress_remaining "$now")"
        if [[ -z $remaining ]] && (( est_total > 0 )); then
          # Noch kein Stufenwechsel gemessen: Herstellerangabe nutzen.
          if (( attached )); then
            # Bei einem übernommenen Test kennen wir den echten Startzeitpunkt
            # nicht, nur den gemeldeten Fortschritt.
            remaining=$(( est_total * (100 - pct) / 100 ))
          elif (( elapsed < est_total )); then
            remaining=$(( est_total - elapsed ))
          fi
        fi
      fi

      rem_txt="-"
      [[ -n $remaining ]] && rem_txt="$(human_duration "$remaining")"

      line=$(printf '%s %3d%%  vergangen: %s  verbleibend: %s' \
        "$(bar_for_percent "$pct" "$BAR_WIDTH")" "$pct" \
        "$(human_duration "$elapsed")" "$rem_txt")
    elif (( est_total > 0 && elapsed < est_total )); then
      # Kein gemessener Fortschritt: Herstellerschätzung hochrechnen.
      # Der Balken darf dabei nie zurückspringen.
      pct=$(( elapsed * 100 / est_total ))
      (( pct < max_pct )) && pct=$max_pct
      line=$(printf '%s ~%3d%%  vergangen: %s  verbleibend: %s' \
        "$(bar_for_percent "$pct" "$BAR_WIDTH")" "$pct" \
        "$(human_duration "$elapsed")" "$(human_duration $(( est_total - elapsed )))")
    else
      pct=-1
      line=$(printf '%s  ---  vergangen: %s  verbleibend: -' \
        "$(bar_for_percent 0 "$BAR_WIDTH")" "$(human_duration "$elapsed")")
    fi

    is_int "$pct" && (( pct > max_pct )) && max_pct=$pct

    if [[ -z $line ]]; then
      :
    elif (( is_tty )); then
      printf '\r\033[K%s' "$line"
    elif [[ $pct != "$last_pct" ]]; then
      # Ohne Terminal wäre eine Statuszeile pro Abfrage nur Rauschen.
      printf '%s\n' "$line"
      last_pct="$pct"
    fi

    (( WATCH_ABORT )) && break

    if (( running == 0 )); then
      # Erst aufhören, wenn zwei Abfragen keinen Test mehr sehen, wenn der
      # Test nach der Anlaufzeit noch immer nicht läuft, oder wenn das
      # Laufwerk dauerhaft nicht mehr lesbar antwortet.
      if (( seen_running == 1 && idle_polls >= 2 )); then
        break
      fi
      if (( seen_running == 0 && poll_errors == 0 && elapsed >= START_GRACE )); then
        break
      fi
      if (( poll_errors >= MAX_POLL_ERRORS )); then
        break
      fi
    fi

    if (( seen_running && (running || poll_errors) )); then
      interval=$POLL_INTERVAL
    else
      interval=$STARTUP_INTERVAL
    fi
    sleep "$interval"

    (( WATCH_ABORT )) && break
  done

  trap - INT

  if (( WATCH_ABORT == 0 && poll_errors < MAX_POLL_ERRORS )); then
    # Wie ist der Test ausgegangen? Ohne Beleg für einen fehlerfreien Abschluss
    # gibt es keinen vollen Balken.
    log="$(smartctl_dev -l selftest 2>/dev/null || true)"
    rows="$(selftest_rows "$log")"
    selftest_log_readable "$log" && TEST_LOG="$log"

    if (( base_ok )); then
      [[ $rows != "$base_rows" ]] && new_entry=1
    else
      new_entry=$seen_running
    fi

    (( new_entry )) && result="$(selftest_line_status "$(last_selftest_line "$log")")"
    if [[ $result == "unknown" && -n $POLL_RESULT ]] && (( seen_running )); then
      result="$POLL_RESULT"
    fi
    TEST_RESULT="$result"

    if [[ $result == "ok" ]]; then
      line=$(printf '%s %3d%%  vergangen: %s  verbleibend: %s' \
        "$(bar_for_percent 100 "$BAR_WIDTH")" 100 "$(human_duration "$elapsed")" "0s")
      if (( is_tty )); then
        printf '\r\033[K%s' "$line"
      else
        printf '%s\n' "$line"
      fi
    fi
  fi

  (( is_tty )) && echo
  echo

  if (( WATCH_ABORT )); then
    info "Anzeige abgebrochen. Der Test läuft im Hintergrund weiter."
  elif (( poll_errors >= MAX_POLL_ERRORS )); then
    warn "Das Laufwerk liefert keinen lesbaren Selbsttest-Status. Ob der Test noch läuft und wie er ausging, ist offen."
    ACTION_FAILED=1
  elif [[ $result == "ok" ]]; then
    info "Test abgeschlossen."
  elif [[ $result == "failed" ]]; then
    warn "Der Test ist beendet, aber nicht fehlerfrei. Details stehen im Selbsttest-Log unten."
  elif [[ $result == "aborted" ]]; then
    warn "Der Test wurde abgebrochen, bevor er fertig war."
    ACTION_FAILED=1
  elif (( seen_running == 0 )); then
    warn "Es wurde kein laufender Selbsttest erkannt, und das Selbsttest-Log enthält keinen neuen Eintrag. Vermutlich hat das Laufwerk den Test nicht ausgeführt."
    ACTION_FAILED=1
  else
    warn "Der Test läuft nicht mehr, sein Ergebnis ließ sich aber nicht bestätigen."
    ACTION_FAILED=1
  fi

  return 0
}

# --- Auswertung --------------------------------------------------------------

show_full_smart() {
  echo
  smartctl_dev -x
  if ! smart_reached $?; then
    err "Die SMART-Daten von $SMART_TARGET konnten nicht gelesen werden."
    ACTION_FAILED=1
  fi
  return 0
}

# Liest ein Attribut aus der Tabelle von "smartctl -A".
# Die Spaltenposition wird aus der Kopfzeile bestimmt, weil smartctl je nach
# Ausgabeformat ("old" oder "brief") unterschiedlich viele Spalten druckt.
ata_field() {
  local name="$1" col="$2" text="$3"
  awk -v name="$name" -v col="$col" '
    /ATTRIBUTE_NAME/ {
      idx = 0
      for (i = 1; i <= NF; i++) if ($i == col) idx = i
      next
    }
    idx > 0 && $2 == name { print $idx; exit }
  ' <<<"$text"
}

ata_raw() { ata_field "$1" "RAW_VALUE" "$2"; }
ata_val() { ata_field "$1" "VALUE"     "$2"; }

# Gibt 1 aus, wenn die Tabelle mindestens eine Attributzeile enthält, sonst 0.
# Eine Kopfzeile allein (abgeschnittene Antwort) sagt nichts über das Laufwerk.
ata_has_rows() {
  awk '
    /ATTRIBUTE_NAME/ { head = 1; next }
    head && $1 ~ /^[0-9]+$/ && NF >= 4 { found = 1; exit }
    END { print found + 0 }
  ' <<<"$1"
}

# Listet Attribute, die gerade unter ihrer Herstellerschwelle liegen
# (WHEN_FAILED = FAILING_NOW, im "brief"-Format FAIL = NOW).
# $1 = "pre" für Pre-fail-Attribute (Ausfallvorboten), "old" für Old_age.
ata_failing_now() {
  local want="$1" text="$2"
  awk -v want="$want" '
    /ATTRIBUTE_NAME/ {
      wf = ty = fa = fl = 0
      for (i = 1; i <= NF; i++) {
        if ($i == "WHEN_FAILED") wf = i
        if ($i == "TYPE")        ty = i
        if ($i == "FAIL")        fa = i
        if ($i == "FLAGS")       fl = i
      }
      next
    }
    (wf && ty && $wf == "FAILING_NOW") || (fa && fl && $fa == "NOW") {
      pre = wf ? ($ty == "Pre-fail") : (substr($fl, 1, 1) == "P")
      if ((want == "pre") == pre) { printf "%s%s", sep, $2; sep = ", " }
    }
  ' <<<"$text"
}

# Liest eine "Schlüssel: Wert"-Zeile, wie sie smartctl für NVMe und SCSI druckt.
kv_field() {
  local key="$1" text="$2" val
  val=$(grep -iE "^${key}:" <<<"$text" | head -n1 | cut -d: -f2- || true)
  trim "$val"
}

# Wertet Ausgabe ($1) und Rückgabewert ($2) von "smartctl -H" aus.
health_state_from() {
  local out="$1" rc="${2:-0}"

  # SCSI/SAS: "Warning - specified temperature exceeded" und ähnliche. Das muss
  # zuerst kommen, denn smartctl setzt Bit 3 auch bei bloßen Warnungen, und
  # eine davon lautet "Warning - background self-test failed".
  if grep -qiE '^SMART Health Status:[[:space:]]*WARNING' <<<"$out"; then
    printf 'WARNUNG'; return 0
  fi
  # Bit 3 = DISK FAILING. Gilt auch, wenn der Text dazu fehlt.
  if (( rc & 8 )); then
    printf 'FAILED'; return 0
  fi
  if grep -qiE '^SMART overall-health self-assessment test result:[[:space:]]*PASSED' <<<"$out"; then
    printf 'PASSED'; return 0
  fi
  if grep -qiE '^SMART Health Status:[[:space:]]*OK' <<<"$out"; then
    printf 'PASSED'; return 0
  fi
  if grep -qiE '^SMART overall-health self-assessment test result:[[:space:]]*FAILED' <<<"$out"; then
    printf 'FAILED'; return 0
  fi
  if grep -qiE '^SMART Health Status:.*(FAIL|BAD)' <<<"$out"; then
    printf 'FAILED'; return 0
  fi
  if grep -qiE 'FAILING_NOW' <<<"$out"; then
    printf 'FAILED'; return 0
  fi

  printf 'UNBEKANNT'
}

# Entfernt den Versions-/Copyright-Vorspann von smartctl aus einer Ausgabe.
strip_banner() {
  awk '
    !started && (/^smartctl [0-9]/ || /^Copyright \(C\)/ || /^[[:space:]]*$/) { next }
    { started = 1; print }
  ' <<<"${1-}"
}

# Alle Einträge des Selbsttest-Logs, der jüngste zuerst. ATA und SCSI schreiben
# "# 1  Short offline ...", NVMe " 0   Short ...". Die Testart wird nicht
# geprüft: Bei unbekannten Arten steht dort "Unknown (0x3)". Zwei Leerzeichen
# nach der Nummer trennen NVMe-Einträge von Sätzen wie "1 of 2 failed
# self-tests are outdated ...".
selftest_rows() {
  awk '
    /^#[[:space:]]*[0-9]+[[:space:]]/ { print; next }
    /^[[:space:]]*[0-9]+[[:space:]][[:space:]]+[A-Za-z]/ { print }
  ' <<<"$1"
}

# Der jüngste Eintrag.
last_selftest_line() {
  local rows
  rows="$(selftest_rows "$1")"
  printf '%s' "${rows%%$'\n'*}"
}

# Ist das ein gelesenes Log, also Einträge oder die Auskunft, dass es leer ist?
selftest_log_readable() {
  [[ -n "$(selftest_rows "$1")" ]] || grep -qiE 'No self-tests (have been )?logged' <<<"$1"
}

# Ordnet einen Selbsttest-Logeintrag ein:
#   ok      = fehlerfrei abgeschlossen
#   failed  = mit Fehler beendet (Lesefehler, fehlgeschlagenes Segment ...)
#   aborted = abgebrochen oder unterbrochen, sagt nichts über das Laufwerk
#   unclear = Eintrag mit unbekanntem Status, z. B. "Unknown result (0xa)"
#   unknown = kein Eintrag oder Test noch "in progress"
# Fehler werden vor Abbrüchen geprüft, weil auch die Testart in der Zeile steht
# ("Abort offline test").
selftest_line_status() {
  local line="$1"

  if [[ -z $line ]]; then
    printf 'unknown'
  elif grep -qiE 'without error' <<<"$line"; then
    printf 'ok'
  elif grep -qiE 'in progress' <<<"$line"; then
    printf 'unknown'
  elif grep -qiE 'fail|error|damage' <<<"$line"; then
    # "damage": ATA meldet "Completed: handling damage??"
    printf 'failed'
  elif grep -qiE 'aborted|interrupted' <<<"$line"; then
    printf 'aborted'
  elif grep -qiE 'completed([[:space:]]|$)' <<<"$line"; then
    # SCSI: schlicht "Completed", ohne Doppelpunkt oder Komma dahinter
    printf 'ok'
  else
    printf 'unclear'
  fi
}

# Kurzbeschreibung zu selftest_line_status für die Werteliste.
selftest_status_text() {
  case "$1" in
    ok)      printf 'fehlerfrei' ;;
    failed)  printf 'mit Fehler beendet' ;;
    aborted) printf 'abgebrochen' ;;
    unclear) printf 'Ergebnis unklar, siehe Log' ;;
    *)       printf 'unbekannt' ;;
  esac
}

summary_nvme() {
  local health_state="$1" attrs="$2" st_status="${3:-unknown}"
  local temp pct_used spare spare_thr crit media_err poh
  local verdict message

  temp="$(kv_field 'Temperature' "$attrs")"
  pct_used="$(kv_field 'Percentage Used' "$attrs")"
  spare="$(kv_field 'Available Spare' "$attrs")"
  spare_thr="$(kv_field 'Available Spare Threshold' "$attrs")"
  crit="$(kv_field 'Critical Warning' "$attrs")"
  media_err="$(kv_field 'Media and Data Integrity Errors' "$attrs")"
  poh="$(kv_field 'Power On Hours' "$attrs")"

  # Eine Schwelle von 0 % heißt "nicht angegeben". Virtuelle NVMe-Laufwerke
  # (QEMU) melden Reserve und Schwelle beide mit 0 % und sind völlig gesund.
  if [[ $health_state == "FAILED" ]]; then
    verdict="Kritisch"
    message="SMART meldet einen klaren Fehler. Bitte sofort sichern und das Laufwerk ersetzen."
    escalate $EXIT_CRIT
  elif [[ -n $spare_thr ]] && (( $(num_or "$spare_thr" 0) > 0 )) \
    && (( $(num_or "$spare" 100) <= $(num_or "$spare_thr" 0) )); then
    verdict="Kritisch"
    message="Die Reserveblöcke sind auf oder unter die Herstellerschwelle gefallen. Sofort sichern."
    escalate $EXIT_CRIT
  elif (( $(num_or "$crit" 0) > 0 )); then
    verdict="Auffällig"
    message="Die NVMe meldet eine kritische Warnung. Das Laufwerk sollte beobachtet und zeitnah gesichert werden."
    escalate $EXIT_WARN
  elif [[ $st_status == "failed" ]]; then
    verdict="Auffällig"
    message="Der jüngste Selbsttest wurde nicht fehlerfrei beendet. Backup anlegen und das Laufwerk im Auge behalten."
    escalate $EXIT_WARN
  elif (( $(num_or "$pct_used" 0) >= 90 )); then
    verdict="Abgenutzt"
    message="Die SSD hat schon viel Lebensdauer verbraucht. Sie läuft noch, aber das Ende rückt näher."
    escalate $EXIT_WARN
  elif (( $(num_or "$media_err" 0) > 0 )); then
    verdict="Auffällig"
    message="Es wurden Medien-/Datenfehler gezählt. Ein Backup ist sinnvoll, auch wenn das Laufwerk noch arbeiten kann."
    escalate $EXIT_WARN
  elif [[ $health_state == "UNBEKANNT" && -z $temp$pct_used$spare$crit$media_err$poh ]]; then
    # $attrs selbst ist nie leer: smartctl schreibt immer seinen Vorspann.
    verdict="Unbekannt"
    message="Es konnten keine SMART-Werte gelesen werden. Der Zustand lässt sich nicht beurteilen."
    escalate $EXIT_WARN
  else
    verdict="Unauffällig"
    message="Das Laufwerk wirkt aktuell gesund und unauffällig."
  fi

  echo
  printf 'Zustand: %s\n' "$verdict"
  echo "$message"
  echo
  echo "Wichtige Werte:"
  echo "- SMART-Health: ${health_state}"
  [[ $st_status != "unknown" ]] && echo "- Letzter Selbsttest: $(selftest_status_text "$st_status")"
  [[ -n $temp      ]] && echo "- Temperatur: ${temp}"
  [[ -n $pct_used  ]] && echo "- Verschleiß (Percentage Used): ${pct_used}"
  [[ -n $spare     ]] && echo "- Verbleibende Reserve: ${spare}"
  [[ -n $spare_thr ]] && echo "- Reserve-Schwelle: ${spare_thr}"
  [[ -n $crit      ]] && echo "- Kritische Warnung: ${crit}"
  [[ -n $media_err ]] && echo "- Media-/Datenfehler: ${media_err}"
  [[ -n $poh       ]] && echo "- Betriebsstunden: ${poh}"
  return 0
}

# SAS/SCSI hat keine Attributtabelle, sondern einzelne Zeilen wie
# "Elements in grown defect list: 0". Die Grown Defect List ist das Gegenstück
# zu den Reallocated Sectors bei ATA; "Percentage used endurance indicator"
# gibt es nur bei SAS-SSDs.
summary_scsi() {
  local health_state="$1" attrs="$2" st_status="${3:-unknown}"
  local temp defects endurance poh
  local verdict message

  temp="$(kv_field 'Current Drive Temperature' "$attrs")"
  [[ $temp =~ [0-9] ]] || temp=""
  defects="$(kv_field 'Elements in grown defect list' "$attrs")"
  endurance="$(kv_field 'Percentage used endurance indicator' "$attrs")"
  poh=$(grep -oiE 'Accumulated power on time, hours:minutes[[:space:]]+[0-9]+' <<<"$attrs" \
        | grep -oE '[0-9]+$' | head -n1 || true)

  if [[ $health_state == "FAILED" ]]; then
    verdict="Kritisch"
    message="SMART meldet einen klaren Fehler. Bitte sofort sichern und das Laufwerk ersetzen."
    escalate $EXIT_CRIT
  elif [[ $health_state == "WARNUNG" ]]; then
    verdict="Auffällig"
    message="Das Laufwerk meldet über den SMART-Status eine Warnung, etwa zur Temperatur. Details zeigt Aktion 1."
    escalate $EXIT_WARN
  elif (( $(num_or "$defects" 0) > 0 )); then
    verdict="Auffällig"
    message="Es gibt auffällige Speicherblöcke. Noch kein Totalschaden, aber Backup und Kontrolle sind ratsam."
    escalate $EXIT_WARN
  elif [[ $st_status == "failed" ]]; then
    verdict="Auffällig"
    message="Der jüngste Selbsttest wurde nicht fehlerfrei beendet. Backup anlegen und das Laufwerk im Auge behalten."
    escalate $EXIT_WARN
  elif (( $(num_or "$endurance" 0) >= 90 )); then
    verdict="Abgenutzt"
    message="Die SSD hat schon viel Lebensdauer verbraucht. Sie läuft noch, aber das Ende rückt näher."
    escalate $EXIT_WARN
  elif [[ $health_state == "UNBEKANNT" && -z $temp$defects$endurance$poh ]]; then
    # $attrs selbst ist nie leer: smartctl schreibt immer seinen Vorspann.
    verdict="Unbekannt"
    message="Es konnten keine SMART-Werte gelesen werden. Der Zustand lässt sich nicht beurteilen."
    escalate $EXIT_WARN
  else
    verdict="Unauffällig"
    message="Das Laufwerk wirkt aktuell gesund und unauffällig."
  fi

  echo
  printf 'Zustand: %s\n' "$verdict"
  echo "$message"
  echo
  echo "Wichtige Werte:"
  echo "- SMART-Health: ${health_state}"
  [[ $st_status != "unknown" ]] && echo "- Letzter Selbsttest: $(selftest_status_text "$st_status")"
  [[ -n $temp      ]] && echo "- Temperatur: ${temp}"
  [[ -n $poh       ]] && echo "- Betriebsstunden: ${poh}"
  [[ -n $endurance ]] && echo "- Verschleiß (Percentage used endurance): ${endurance}"
  [[ -n $defects   ]] && echo "- Grown Defects: ${defects}"
  return 0
}

summary_ata() {
  local health_state="$1" attrs="$2" st_status="${3:-unknown}"
  local realloc realloc_ev pending uncorr temp wear poh wear_num
  local failing_pre failing_old has_table
  local verdict message

  realloc="$(ata_raw Reallocated_Sector_Ct "$attrs")"
  realloc_ev="$(ata_raw Reallocated_Event_Count "$attrs")"
  pending="$(ata_raw Current_Pending_Sector "$attrs")"
  uncorr="$(ata_raw Offline_Uncorrectable "$attrs")"
  poh="$(ata_raw Power_On_Hours "$attrs")"
  temp="$(ata_raw Temperature_Celsius "$attrs")"
  [[ -z $temp ]] && temp="$(ata_raw Airflow_Temperature_Cel "$attrs")"

  # Restlebensdauer steht im NORMALISIERTEN Wert (Spalte VALUE), nicht im Rohwert.
  wear="$(ata_val Wear_Leveling_Count "$attrs")"
  [[ -z $wear ]] && wear="$(ata_val Percent_Lifetime_Remain "$attrs")"
  [[ -z $wear ]] && wear="$(ata_val Media_Wearout_Indicator "$attrs")"
  [[ -z $wear ]] && wear="$(ata_val SSD_Life_Left "$attrs")"
  wear_num="$(num_value "$wear")"

  # smartctl -H meldet PASSED, solange nur Old_age-Attribute oder einzelne
  # Werte unter der Schwelle liegen. Deshalb die Tabelle selbst prüfen.
  failing_pre="$(ata_failing_now pre "$attrs")"
  failing_old="$(ata_failing_now old "$attrs")"
  has_table="$(ata_has_rows "$attrs")"

  if [[ $health_state == "FAILED" ]]; then
    verdict="Kritisch"
    message="SMART meldet einen klaren Fehler. Bitte sofort sichern und das Laufwerk ersetzen."
    escalate $EXIT_CRIT
  elif [[ -n $failing_pre ]]; then
    verdict="Kritisch"
    message="Ein Ausfallvorbote liegt unter der Herstellerschwelle (${failing_pre}). Bitte sofort sichern und das Laufwerk ersetzen."
    escalate $EXIT_CRIT
  elif (( $(num_or "$realloc" 0)    > 0 )) \
    || (( $(num_or "$realloc_ev" 0) > 0 )) \
    || (( $(num_or "$pending" 0)    > 0 )) \
    || (( $(num_or "$uncorr" 0)     > 0 )); then
    verdict="Auffällig"
    message="Es gibt auffällige Speicherblöcke. Noch kein Totalschaden, aber Backup und Kontrolle sind ratsam."
    escalate $EXIT_WARN
  elif [[ $st_status == "failed" ]]; then
    verdict="Auffällig"
    message="Der jüngste Selbsttest wurde nicht fehlerfrei beendet. Backup anlegen und das Laufwerk im Auge behalten."
    escalate $EXIT_WARN
  elif [[ -n $failing_old ]]; then
    verdict="Auffällig"
    message="Ein Alterungswert liegt gerade unter der Herstellerschwelle (${failing_old}). Ursache prüfen, Backup ist ratsam."
    escalate $EXIT_WARN
  elif is_int "$wear_num" && (( wear_num < 20 )); then
    verdict="Stark genutzt"
    message="Die Restlebensdauer liegt unter 20 Prozent. Das Laufwerk ist noch nutzbar, Ersatz sollte eingeplant werden."
    escalate $EXIT_WARN
  elif [[ $health_state == "UNBEKANNT" ]] && (( has_table == 0 )); then
    # $attrs selbst ist nie leer: smartctl schreibt immer seinen Vorspann.
    verdict="Unbekannt"
    message="Es konnten keine SMART-Werte gelesen werden. Der Zustand lässt sich nicht beurteilen."
    escalate $EXIT_WARN
  else
    verdict="Unauffällig"
    message="Das Laufwerk wirkt aktuell gesund und unauffällig."
  fi

  echo
  printf 'Zustand: %s\n' "$verdict"
  echo "$message"
  echo
  echo "Wichtige Werte:"
  echo "- SMART-Health: ${health_state}"
  [[ $st_status != "unknown" ]] && echo "- Letzter Selbsttest: $(selftest_status_text "$st_status")"
  [[ -n $temp       ]] && echo "- Temperatur: ${temp} °C"
  [[ -n $poh        ]] && echo "- Betriebsstunden: ${poh}"
  [[ -n $wear_num   ]] && echo "- Restlebensdauer (normalisiert): ${wear_num} %"
  [[ -n $realloc    ]] && echo "- Reallocated Sectors: ${realloc}"
  [[ -n $realloc_ev ]] && echo "- Reallocated Events: ${realloc_ev}"
  [[ -n $pending    ]] && echo "- Pending Sectors: ${pending}"
  [[ -n $uncorr     ]] && echo "- Uncorrectable: ${uncorr}"
  return 0
}

friendly_summary() {
  local family="$1"
  local health_output health_rc health_state attrs selftest_log st_status

  health_output="$(smartctl_dev -H 2>/dev/null)"
  health_rc=$?
  health_state="$(health_state_from "$health_output" "$health_rc")"

  attrs="$(smartctl_dev -A 2>/dev/null || true)"
  # Den Verschleiß von SAS-SSDs druckt smartctl bei -H, nicht bei -A.
  [[ $family == "scsi" ]] && attrs+=$'\n'"$health_output"

  # Ein fehlgeschlagener Selbsttest gehört in die Bewertung selbst. Sonst
  # stünde "Zustand: Unauffällig" direkt über einem Lesefehler im Log.
  selftest_log="$(smartctl_dev -l selftest 2>/dev/null || true)"
  # Lässt sich das Log jetzt nicht lesen, gilt der Stand vom Ende des gerade
  # beobachteten Tests. Ein dort erkannter Fehler darf nicht verloren gehen.
  if [[ -n $TEST_LOG ]] && ! selftest_log_readable "$selftest_log"; then
    selftest_log="$TEST_LOG"
  fi
  st_status="$(selftest_line_status "$(last_selftest_line "$selftest_log")")"
  [[ $TEST_RESULT == "failed" ]] && st_status="failed"

  case "$family" in
    nvme) summary_nvme "$health_state" "$attrs" "$st_status" ;;
    scsi) summary_scsi "$health_state" "$attrs" "$st_status" ;;
    *)    summary_ata  "$health_state" "$attrs" "$st_status" ;;
  esac

  echo
  echo "Letztes Selbsttest-Log:"
  selftest_log="$(strip_banner "$selftest_log")"
  if [[ -n $selftest_log ]]; then
    printf '%s\n' "$selftest_log"
  else
    echo "(kein Selbsttest-Log verfügbar)"
  fi
  return 0
}

# --- Argumente ---------------------------------------------------------------

parse_args() {
  while (( $# > 0 )); do
    case "$1" in
      -h|--help)    usage; exit $EXIT_OK ;;
      -V|--version) printf '%s %s\n' "$PROGNAME" "$VERSION"; exit $EXIT_OK ;;
      -d|--device)
        # Auch leer ablehnen: Bei -d "$DISK" mit nicht gesetzter Variable würde
        # sonst ungefragt das einzige vorhandene Laufwerk gewählt.
        [[ -n ${2-} && -n ${2//[[:space:]]/} ]] || { err "$1 benötigt ein Gerät als Argument."; exit $EXIT_USAGE; }
        OPT_DEVICE="$2"; shift 2 ;;
      -a|--action)
        (( $# >= 2 )) || { err "$1 benötigt eine Zahl von 1 bis 5."; exit $EXIT_USAGE; }
        case "$2" in
          1|2|3|4|5) OPT_ACTION="$2" ;;
          *) err "Ungültige Aktion: $2 (erlaubt: 1 bis 5)"; exit $EXIT_USAGE ;;
        esac
        shift 2 ;;
      --) shift; break ;;
      -*) err "Unbekannte Option: $1"; echo >&2; usage >&2; exit $EXIT_USAGE ;;
      *)  err "Unerwartetes Argument: $1"; exit $EXIT_USAGE ;;
    esac
  done
}

# --- Hauptlogik --------------------------------------------------------------

main() {
  parse_args "$@"
  check_requirements
  select_device

  sel_proto="$(device_proto "$sel_dev" "$sel_tran")"

  if ! resolve_smart_access "$sel_dev"; then
    err "smartctl kann $(smart_target "$sel_dev") nicht ansprechen (auch nicht mit -d sat/nvme/scsi)."
    exit $EXIT_USAGE
  fi

  # Was tatsächlich antwortet, zählt mehr als der Gerätename. "sata" ist nur
  # die Vorgabe für Geräte ohne TRAN-Angabe und wird dann korrigiert.
  sel_family="$(detect_family "$SMART_INFO" "$sel_proto")"
  if [[ $sel_proto == "sata" && $sel_family != "ata" ]]; then
    sel_proto="$sel_family"
  fi

  echo
  printf 'Ausgewählt:  %s  %s  %s  (%s)\n' "$sel_dev" "$sel_size" "$sel_model" "$sel_tran"
  printf 'SMART-Ziel:  %s\n' "$SMART_TARGET"
  printf 'Erkannt als: %s\n' "$sel_proto"

  case "$sel_proto" in
    usb)
      echo
      warn "USB-Gehäuse leiten SMART-Kommandos oft nur unvollständig durch. Selbsttests können scheitern oder falsche Werte liefern."
      ;;
    other)
      echo
      warn "Für diesen Transporttyp sind SMART-Daten in der Regel nicht verfügbar."
      ;;
  esac
  echo

  select_action

  case "$OPT_ACTION" in
    1) show_full_smart ;;
    2) start_selftest short "$sel_family"
       friendly_summary "$sel_family" ;;
    3) start_selftest long "$sel_family"
       friendly_summary "$sel_family" ;;
    4) friendly_summary "$sel_family" ;;
    5) abort_selftest "$sel_family" ;;
  esac

  # Ein nicht ausgeführter Auftrag darf nicht als Erfolg enden. Ein Befund über
  # das Laufwerk (1 oder 2) ist aber wichtiger und bleibt als Exitcode stehen.
  if (( ACTION_FAILED && RESULT_CODE == EXIT_OK )); then
    RESULT_CODE=$EXIT_USAGE
  fi

  exit "$RESULT_CODE"
}

main "$@"

#!/usr/bin/env bash
#
# smart-monitor.en.sh — Interactive SMART and self-test checker
#
# Checks drives (SATA, NVMe, SAS/SCSI, USB) using smartctl, starts short or
# extended self-tests, shows progress with a progress bar and a remaining-time
# estimate, and summarises the drive's condition in plain language.
#
# Requires: bash, smartmontools (smartctl), util-linux (lsblk), root privileges
#
# Behaviour:
#   - lists all drives via lsblk (parsed with a regex, never with eval)
#   - detects the transport (nvme / sata / usb / scsi / other)
#   - works out the right -d arguments for smartctl automatically
#   - uses the controller node on NVMe (/dev/nvme0 instead of /dev/nvme0n1)
#   - attaches to an already running self-test instead of disturbing it
#
# Exit codes:
#   0 = healthy / display only
#   1 = suspicious or heavily worn
#   2 = critical (SMART FAILED)
#   3 = usage error / missing prerequisites / request not carried out
#
# License: MIT

set -u
set -o pipefail
export LC_ALL=C

PROGNAME="${0##*/}"
VERSION="1.2.1"

# --- Constants ---------------------------------------------------------------

POLL_INTERVAL=10        # seconds between two progress queries
STARTUP_INTERVAL=3      # query interval while the test is still spinning up
START_GRACE=20          # seconds to wait for the test to actually start
MAX_POLL_ERRORS=6       # this many unreadable queries in a row end the display
BAR_WIDTH=30            # width of the progress bar

# Largest number we use in bash arithmetic without risking an overflow (int64).
NUM_MAX=999999999999999999

EXIT_OK=0
EXIT_WARN=1
EXIT_CRIT=2
EXIT_USAGE=3

# --- Global state ------------------------------------------------------------

RESULT_CODE=$EXIT_OK
ACTION_FAILED=0         # 1 = the request itself (test, abort, display) failed
WATCH_ABORT=0

# Result and log of the self-test just watched, for the summary.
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

# --- Output helpers ----------------------------------------------------------

err()  { printf 'Error: %s\n' "$*" >&2; }
info() { printf '%s\n' "$*"; }
warn() { printf 'Note: %s\n' "$*"; }

usage() {
  cat <<EOF
$PROGNAME $VERSION — SMART health and self-tests for storage devices

Usage:
  sudo $PROGNAME [options]

Options:
  -d, --device DEVICE  Pick a drive directly (e.g. /dev/sda, /dev/nvme0n1)
  -a, --action N       Pick an action directly:
                         1 = show full SMART data
                         2 = short self-test
                         3 = extended self-test
                         4 = summary only (no test)
                         5 = abort a running self-test
  -h, --help           Show this help
  -V, --version        Show the version

When -d and -a are given together the script runs without any prompts, which
makes it suitable for cron jobs and other scripts.

Exit codes:
  0  healthy or display only
  1  suspicious / heavily worn
  2  critical (SMART FAILED)
  3  usage error, missing prerequisites or request not carried out
     (e.g. self-test not started, aborted or without a result)

Examples:
  sudo $PROGNAME
  sudo $PROGNAME -d /dev/sda -a 4
  sudo $PROGNAME --device /dev/nvme0n1 --action 2
EOF
}

# Raises the result code but never lowers it.
escalate() {
  local code="$1"
  if (( code > RESULT_CODE )); then
    RESULT_CODE=$code
  fi
  return 0
}

# --- General helpers ---------------------------------------------------------

is_int() { [[ ${1-} =~ ^[0-9]+$ ]]; }

lower() { printf '%s' "${1-}" | tr '[:upper:]' '[:lower:]'; }

trim() {
  local s="${1-}"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Removes leading zeros so that (( )) does not read the value as octal.
strip_zeros() {
  local s="${1-}"
  while [[ ${#s} -gt 1 && ${s:0:1} == "0" ]]; do
    s="${s:1}"
  done
  printf '%s' "$s"
}

# Turns smartctl values into a plain decimal number.
# Handles hex ("0x04"), units ("35 Celsius"), percentages ("5%") and thousands
# separators ("1,234"). Returns an empty string when nothing can be read.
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
  # Very large raw values would overflow 64-bit arithmetic and could turn
  # negative. We cap them instead.
  if (( ${#n} > 18 )); then
    printf '%s' "$NUM_MAX"
  else
    printf '%s' "$n"
  fi
}

# Return the number in $1, or $2 (default 0) if it cannot be read.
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

# --- smartctl plumbing -------------------------------------------------------

# smartctl returns a bitmask, not a classic success status:
#   bit 0 = command line was wrong
#   bit 1 = device could not be opened
#   bit 2 = a single SMART command failed
#   bit 3..7 = health findings (DISK FAILING, error log entries, ...)
# The value is passed on unchanged because its meaning depends on the call:
# when reading, bit 2 is mostly harmless (an optional log is missing); when
# starting or aborting a test it means that the command failed.
smart_exec() {
  local out rc
  out="$("$@" 2>&1)"
  rc=$?
  [[ -n $out ]] && printf '%s\n' "$out"
  return "$rc"
}

# Bit 0 and bit 1 mean: the device did not answer at all.
smart_reached() { (( ($1 & 3) == 0 )); }

# Did the drive accept a start or abort command?
# $1 = return value, $2 = output, $3 = regex of the success message
#
# The return value alone is not enough. If an ATA drive does not announce
# self-tests, smartctl sets bit 2 and starts the test anyway. Conversely,
# missing NVMe self-tests and disabled SMART only show up in the text, with a
# return value of 0.
command_accepted() {
  local rc="$1" out="$2" success="$3"
  grep -qiE "$success" <<<"$out" && return 0
  (( (rc & 7) == 0 )) || return 1
  ! grep -qiE 'not supported|SMART Disabled' <<<"$out"
}

# Map an NVMe namespace to its controller node:
# /dev/nvme0n1 -> /dev/nvme0
smart_target() {
  local dev="$1"
  case "$dev" in
    /dev/nvme*n[0-9]*) printf '%s' "${dev%%n[0-9]*}" ;;
    *)                 printf '%s' "$dev" ;;
  esac
}

# Determines target and -d arguments for the selected device exactly once.
# Sets the global variables SMART_TARGET, SMART_ARGS and SMART_INFO.
#
# "-d sat,12" deliberately comes before "-d scsi": SCSI access works with
# almost every USB enclosure but yields no ATA values, so sat,12 would never
# get its turn after it.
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

# Calls smartctl for the resolved device.
smartctl_dev() {
  if (( ${#SMART_ARGS[@]} > 0 )); then
    smart_exec "$SMARTCTL_BIN" "${SMART_ARGS[@]}" "$@" "$SMART_TARGET"
  else
    smart_exec "$SMARTCTL_BIN" "$@" "$SMART_TARGET"
  fi
}

# Classify the transport from the device name and lsblk's TRAN column.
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

# There are three parser families for progress and attribute handling.
parser_family() {
  case "$1" in
    nvme) printf 'nvme' ;;
    scsi) printf 'scsi' ;;
    *)    printf 'ata' ;;
  esac
}

# Determines the parser family from what "smartctl -i" answers.
# That is more reliable than the device name and lsblk's TRAN: an NVMe SSD in a
# USB enclosure, or a SAS drive without a TRAN value, would otherwise be read
# with the wrong parser. The transport only decides when the output gives
# nothing away.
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

# --- Prerequisites -----------------------------------------------------------

check_requirements() {
  local candidate

  if (( EUID != 0 )); then
    err "SMART access needs root privileges. Please run with sudo."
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
    err "smartctl was not found. Please install smartmontools (e.g. apt install smartmontools)."
    exit $EXIT_USAGE
  fi

  if ! command -v lsblk >/dev/null 2>&1; then
    err "lsblk was not found. Please install util-linux."
    exit $EXIT_USAGE
  fi
}

# --- Device selection --------------------------------------------------------

# lsblk -P returns KEY="VALUE" pairs. We parse them with a regex instead of
# eval so that model names coming from firmware cannot execute code.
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
    # zram is a drive in RAM, 0B is usually an empty card reader. Neither has
    # SMART, they would only make the list longer.
    [[ ${lsb[NAME]} == zram* || ${lsb[SIZE]:-} == "0B" ]] && continue

    dev="/dev/${lsb[NAME]}"
    size="${lsb[SIZE]:-}"
    model="${lsb[MODEL]:-}"
    tran="${lsb[TRAN]:-}"

    [[ -z $model ]] && model="Unknown model"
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
  info "Available drives:"
  echo
  for i in "${!DISK_DEV[@]}"; do
    printf '  %d) %-12s %-32.32s %-8s %s\n' \
      "$(( i + 1 ))" "${DISK_SIZE[$i]}" "${DISK_MODEL[$i]}" "${DISK_TRAN[$i]}" "${DISK_DEV[$i]}"
  done
  echo
}

# Reuses model/size from the lsblk listing if the device appears there.
adopt_metadata() {
  local dev="$1" i
  sel_size="-"
  sel_model="Unknown model"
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
      err "$OPT_DEVICE is not an existing block device."
      exit $EXIT_USAGE
    fi
    # Resolve symlinks such as /dev/disk/by-id/... Otherwise neither the lsblk
    # data nor the mapping to the NVMe controller node would match.
    sel_dev="$(readlink -f -- "$OPT_DEVICE" 2>/dev/null || true)"
    [[ -n $sel_dev ]] || sel_dev="$OPT_DEVICE"
    adopt_metadata "$sel_dev"
    return 0
  fi

  if (( ${#DISK_DEV[@]} == 0 )); then
    err "No drives found."
    exit $EXIT_USAGE
  fi

  print_disks

  if (( ${#DISK_DEV[@]} == 1 )); then
    selected=1
    info "Only one drive present, selecting it automatically."
  else
    while true; do
      read -rp "Select the number of the drive: " selected || {
        echo; err "Aborted (no input)."; exit $EXIT_USAGE
      }
      if is_int "$selected" && (( selected >= 1 && selected <= ${#DISK_DEV[@]} )); then
        break
      fi
      echo "Invalid choice."
    done
  fi

  sel_dev="${DISK_DEV[$(( selected - 1 ))]}"
  adopt_metadata "$sel_dev"
}

select_action() {
  if [[ -n $OPT_ACTION ]]; then
    return 0
  fi

  info "What would you like to do?"
  info "  1) show full SMART data"
  info "  2) short self-test"
  info "  3) extended self-test"
  info "  4) summary only (no test)"
  info "  5) abort a running self-test"
  echo

  while true; do
    read -rp "Choice (1/2/3/4/5): " OPT_ACTION || {
      echo; err "Aborted (no input)."; exit $EXIT_USAGE
    }
    case "$OPT_ACTION" in
      1|2|3|4|5) break ;;
      *) echo "Invalid choice." ;;
    esac
  done
}

# --- Self-test support -------------------------------------------------------

selftest_supported() {
  local family="$1" out

  case "$family" in
    nvme)
      # On NVMe the self-test capability shows up either in the capabilities
      # or in the info output, depending on the smartctl version.
      out="$(smartctl_dev -c 2>/dev/null || true)"
      out+=$'\n'"$(smartctl_dev -i 2>/dev/null || true)"
      grep -qiE 'Self[-_ ]?Test' <<<"$out"
      ;;
    scsi)
      # SCSI has no capabilities output. Without a self-test log there are
      # usually no self-tests either.
      out="$(smartctl_dev -l selftest 2>/dev/null || true)"
      ! grep -qiE 'does not support Self[- ]?Test' <<<"$out"
      ;;
    *)
      out="$(smartctl_dev -c 2>/dev/null || true)"
      grep -qiE 'Short self-test routine' <<<"$out"
      ;;
  esac
}

# --- Progress / test duration ------------------------------------------------

# Careful: smartctl breaks the line between the test name and the polling time:
#   Short self-test routine
#   recommended polling time:        (   2) minutes.
# Grepping for the phrase as a whole therefore never matches anything.
recommended_minutes() {
  local mode="$1" family="$2" out key val

  if [[ $family == "scsi" ]]; then
    # SCSI only states the duration of the extended test, in seconds and in
    # the self-test log: "Long (extended) Self-test duration: 6000 seconds".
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

# Running state and progress come from ONE smartctl query. Two separate calls
# per round would wake up spinning disks needlessly and double the polling.
#
# Careful: "Self-test execution status" and "completed" also appear in the
# output when nothing is running; when idle, NVMe explicitly reports
# "No self-test in progress". No yes/no check may rely on those words alone.
#
# POLL_STATE therefore has three values:
#   running    = a test is running
#   idle       = the answer proves that no test is running
#   unreadable = no usable answer. This is not the same as idle: a read error
#                would otherwise look like a finished test.
# POLL_RESULT is the outcome of the last test, as far as the answer names it
# (ATA only; same values as selftest_line_status).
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
      # SCSI/SAS: "-c" tells us nothing here. Running state and (depending on
      # the drive) progress live in the self-test log; the running test is the
      # topmost entry, marked "Self test in progress ...".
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

      # Typically: "90% of test remaining"
      rem=$(grep -oE '[0-9]+% of test remaining' <<<"$out" | grep -oE '^[0-9]+' | head -n1 || true)
      is_int "$rem" && POLL_PCT=$(( 100 - rem ))

      # "Self-test execution status:      ( 121)": the upper nibble is the
      # outcome of the last test, independent of the self-test log.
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
        # Readable, but without a status line: the drive has no self-tests.
        POLL_STATE="idle"
      fi
      ;;
  esac

  return 0
}

# Kind of an already running test (short / long), as far as the self-test log
# ($1) gives it away. Prints nothing when it does not.
running_test_mode() {
  local line
  line="$(grep -iE 'in progress' <<<"$1" | grep -viE 'no self-test in progress' | head -n1 || true)"
  case "$(lower "$line")" in
    *short*)           printf 'short' ;;
    *extended*|*long*) printf 'long' ;;
  esac
  return 0
}

# --- Remaining time from measured progress -----------------------------------
#
# Firmware reports progress in steps: ATA in 10 % steps, NVMe in 1 % steps.
# ATA also reports "90% of test remaining" right after the start. Simply
# extrapolating "elapsed time / percent" therefore yields a remaining time of
# a few minutes at the start of a test that takes hours, and that figure then
# keeps growing until the next step.
#
# So progress is only measured between step changes: from the anchor (test
# start, or the first observed change for a test we attached to) to the most
# recent change. Between two changes the remaining time counts down, but never
# drops below the value that will apply once the next step is reached.
PROG_PREV=""
PROG_STEP=0
PROG_T0=""
PROG_P0=""
PROG_T1=""
PROG_P1=""

# $1 = reported percentage, $2 = now, $3 = test start (empty for a test we
# attached to, whose real start time we do not know)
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

# Prints the remaining time in seconds, or nothing while no step change has
# been measured yet.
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
      info "There is currently no self-test running on $SMART_TARGET."
      return 0
      ;;
    *)
      err "The self-test status of $SMART_TARGET is not readable. No abort was sent."
      ACTION_FAILED=1
      return 0
      ;;
  esac

  info "Aborting the running self-test on $SMART_TARGET ..."
  echo
  out="$(smartctl_dev -X)"
  rc=$?
  printf '%s\n' "$out"
  echo
  if command_accepted "$rc" "$out" 'aborted!|returned without error'; then
    info "Abort requested."
  else
    err "The abort could not be carried out."
    ACTION_FAILED=1
  fi
  return 0
}

# --- Start and watch a self-test ---------------------------------------------

start_selftest() {
  local mode="$1" family="$2"
  local start_ts now elapsed pct remaining est_total est_min rem_txt
  local running=0 seen_running=0 attached=0 interval line last_pct=-1
  local is_tty=0 max_pct=0 idle_polls=0 track_start="" running_mode
  local out rc log rows base_rows base_ok=0 new_entry=0 poll_errors=0 result="unknown"

  [[ -t 1 ]] && is_tty=1

  echo
  printf 'Self-test (%s) on %s\n' "$mode" "$SMART_TARGET"
  echo

  if ! selftest_supported "$family"; then
    warn "The drive does not report self-test support. Trying to start it anyway."
    echo
  fi

  poll_selftest_state "$family"

  # State of the log before the test. Only an entry that is new afterwards
  # proves how this test ended; otherwise an older result would be reported.
  log="$(smartctl_dev -l selftest 2>/dev/null || true)"
  selftest_log_readable "$log" && base_ok=1
  base_rows="$(selftest_rows "$log")"

  if [[ $POLL_STATE == "running" ]]; then
    # The running test may be of a different kind than the one requested.
    # The vendor estimate has to follow the kind that is actually running.
    running_mode="$(running_test_mode "$log")"
    [[ -n $running_mode ]] && mode="$running_mode"
    warn "A self-test ($mode) is already running. No new one is started; the running one is watched."
    attached=1
    seen_running=1
    echo
  else
    out="$(smartctl_dev -t "$mode")"
    rc=$?
    printf '%s\n' "$out"
    if ! command_accepted "$rc" "$out" 'has begun'; then
      echo
      err "The test could not be started."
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
  info "Polling progress. Ctrl+C only stops the display; the test keeps running."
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
      # Either the test has finished, or the query went wrong. The display
      # stays as it is until the next queries settle it.
      :
    elif is_int "$pct"; then
      progress_track "$pct" "$now" "$track_start"

      remaining=""
      if (( pct >= 100 )); then
        remaining=0
      else
        remaining="$(progress_remaining "$now")"
        if [[ -z $remaining ]] && (( est_total > 0 )); then
          # No step change measured yet: fall back to the vendor figure.
          if (( attached )); then
            # For a test we attached to we do not know the real start
            # time, only the reported progress.
            remaining=$(( est_total * (100 - pct) / 100 ))
          elif (( elapsed < est_total )); then
            remaining=$(( est_total - elapsed ))
          fi
        fi
      fi

      rem_txt="-"
      [[ -n $remaining ]] && rem_txt="$(human_duration "$remaining")"

      line=$(printf '%s %3d%%  elapsed: %s  remaining: %s' \
        "$(bar_for_percent "$pct" "$BAR_WIDTH")" "$pct" \
        "$(human_duration "$elapsed")" "$rem_txt")
    elif (( est_total > 0 && elapsed < est_total )); then
      # No measured progress: extrapolate the vendor estimate instead.
      # The bar must never jump backwards while doing so.
      pct=$(( elapsed * 100 / est_total ))
      (( pct < max_pct )) && pct=$max_pct
      line=$(printf '%s ~%3d%%  elapsed: %s  remaining: %s' \
        "$(bar_for_percent "$pct" "$BAR_WIDTH")" "$pct" \
        "$(human_duration "$elapsed")" "$(human_duration $(( est_total - elapsed )))")
    else
      pct=-1
      line=$(printf '%s  ---  elapsed: %s  remaining: -' \
        "$(bar_for_percent 0 "$BAR_WIDTH")" "$(human_duration "$elapsed")")
    fi

    is_int "$pct" && (( pct > max_pct )) && max_pct=$pct

    if [[ -z $line ]]; then
      :
    elif (( is_tty )); then
      printf '\r\033[K%s' "$line"
    elif [[ $pct != "$last_pct" ]]; then
      # Without a terminal, one status line per query would just be noise.
      printf '%s\n' "$line"
      last_pct="$pct"
    fi

    (( WATCH_ABORT )) && break

    if (( running == 0 )); then
      # Only stop once two queries see no test any more, when the test is
      # still not running after the start-up grace period, or when the drive
      # keeps failing to give a readable answer.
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
    # How did the test end? Without proof that it finished cleanly there is
    # no full bar.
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
      line=$(printf '%s %3d%%  elapsed: %s  remaining: %s' \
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
    info "Display stopped. The test keeps running in the background."
  elif (( poll_errors >= MAX_POLL_ERRORS )); then
    warn "The drive does not return a readable self-test status. Whether the test is still running and how it ended is unknown."
    ACTION_FAILED=1
  elif [[ $result == "ok" ]]; then
    info "Test finished."
  elif [[ $result == "failed" ]]; then
    warn "The test has ended, but not without errors. See the self-test log below for details."
  elif [[ $result == "aborted" ]]; then
    warn "The test was aborted before it finished."
    ACTION_FAILED=1
  elif (( seen_running == 0 )); then
    warn "No running self-test was detected, and the self-test log has no new entry. The drive most likely did not carry out the test."
    ACTION_FAILED=1
  else
    warn "The test is no longer running, but its result could not be confirmed."
    ACTION_FAILED=1
  fi

  return 0
}

# --- Evaluation --------------------------------------------------------------

show_full_smart() {
  echo
  smartctl_dev -x
  if ! smart_reached $?; then
    err "The SMART data of $SMART_TARGET could not be read."
    ACTION_FAILED=1
  fi
  return 0
}

# Reads one attribute from the table produced by "smartctl -A".
# The column position is taken from the header line because smartctl prints a
# different number of columns depending on the output format ("old" or "brief").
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

# Prints 1 if the table has at least one attribute row, otherwise 0.
# A header on its own (truncated answer) says nothing about the drive.
ata_has_rows() {
  awk '
    /ATTRIBUTE_NAME/ { head = 1; next }
    head && $1 ~ /^[0-9]+$/ && NF >= 4 { found = 1; exit }
    END { print found + 0 }
  ' <<<"$1"
}

# Lists attributes that are currently below their vendor threshold
# (WHEN_FAILED = FAILING_NOW, or FAIL = NOW in the "brief" format).
# $1 = "pre" for pre-fail attributes (failure predictors), "old" for old-age.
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

# Reads a "key: value" line as smartctl prints it for NVMe and SCSI.
kv_field() {
  local key="$1" text="$2" val
  val=$(grep -iE "^${key}:" <<<"$text" | head -n1 | cut -d: -f2- || true)
  trim "$val"
}

# Evaluates output ($1) and return value ($2) of "smartctl -H".
health_state_from() {
  local out="$1" rc="${2:-0}"

  # SCSI/SAS: "Warning - specified temperature exceeded" and the like. This has
  # to come first: smartctl sets bit 3 for mere warnings too, and one of them
  # reads "Warning - background self-test failed".
  if grep -qiE '^SMART Health Status:[[:space:]]*WARNING' <<<"$out"; then
    printf 'WARNING'; return 0
  fi
  # Bit 3 = DISK FAILING. Counts even if the matching text is missing.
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

  printf 'UNKNOWN'
}

# Strips smartctl's version/copyright preamble from an output block.
strip_banner() {
  awk '
    !started && (/^smartctl [0-9]/ || /^Copyright \(C\)/ || /^[[:space:]]*$/) { next }
    { started = 1; print }
  ' <<<"${1-}"
}

# All entries of the self-test log, most recent first. ATA and SCSI print
# "# 1  Short offline ...", NVMe " 0   Short ...". The kind of test is not
# checked: unknown kinds appear as "Unknown (0x3)". Two spaces after the
# number tell NVMe entries from sentences such as "1 of 2 failed self-tests
# are outdated ...".
selftest_rows() {
  awk '
    /^#[[:space:]]*[0-9]+[[:space:]]/ { print; next }
    /^[[:space:]]*[0-9]+[[:space:]][[:space:]]+[A-Za-z]/ { print }
  ' <<<"$1"
}

# The most recent entry.
last_selftest_line() {
  local rows
  rows="$(selftest_rows "$1")"
  printf '%s' "${rows%%$'\n'*}"
}

# Is this a log that was read, i.e. entries or the statement that it is empty?
selftest_log_readable() {
  [[ -n "$(selftest_rows "$1")" ]] || grep -qiE 'No self-tests (have been )?logged' <<<"$1"
}

# Classifies a self-test log entry:
#   ok      = finished without error
#   failed  = ended with an error (read failure, failed segment ...)
#   aborted = aborted or interrupted, says nothing about the drive
#   unclear = entry with an unknown status, e.g. "Unknown result (0xa)"
#   unknown = no entry, or the test is still "in progress"
# Errors are checked before aborts because the line also names the kind of
# test ("Abort offline test").
selftest_line_status() {
  local line="$1"

  if [[ -z $line ]]; then
    printf 'unknown'
  elif grep -qiE 'without error' <<<"$line"; then
    printf 'ok'
  elif grep -qiE 'in progress' <<<"$line"; then
    printf 'unknown'
  elif grep -qiE 'fail|error|damage' <<<"$line"; then
    # "damage": ATA reports "Completed: handling damage??"
    printf 'failed'
  elif grep -qiE 'aborted|interrupted' <<<"$line"; then
    printf 'aborted'
  elif grep -qiE 'completed([[:space:]]|$)' <<<"$line"; then
    # SCSI: plain "Completed", with no colon or comma after it
    printf 'ok'
  else
    printf 'unclear'
  fi
}

# Short description of a selftest_line_status value for the key values list.
selftest_status_text() {
  case "$1" in
    ok)      printf 'no errors' ;;
    failed)  printf 'ended with an error' ;;
    aborted) printf 'aborted' ;;
    unclear) printf 'result unclear, see log' ;;
    *)       printf 'unknown' ;;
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

  # A threshold of 0% means "not reported". Virtual NVMe drives (QEMU) report
  # both spare and threshold as 0% and are perfectly healthy.
  if [[ $health_state == "FAILED" ]]; then
    verdict="Critical"
    message="SMART reports a clear failure. Back up immediately and replace the drive."
    escalate $EXIT_CRIT
  elif [[ -n $spare_thr ]] && (( $(num_or "$spare_thr" 0) > 0 )) \
    && (( $(num_or "$spare" 100) <= $(num_or "$spare_thr" 0) )); then
    verdict="Critical"
    message="Spare blocks have dropped to or below the vendor threshold. Back up now."
    escalate $EXIT_CRIT
  elif (( $(num_or "$crit" 0) > 0 )); then
    verdict="Suspicious"
    message="The NVMe reports a critical warning. Keep an eye on this drive and back it up soon."
    escalate $EXIT_WARN
  elif [[ $st_status == "failed" ]]; then
    verdict="Suspicious"
    message="The most recent self-test did not finish without errors. Make a backup and keep an eye on the drive."
    escalate $EXIT_WARN
  elif (( $(num_or "$pct_used" 0) >= 90 )); then
    verdict="Worn"
    message="The SSD has used up a lot of its rated life. It still works, but the end is approaching."
    escalate $EXIT_WARN
  elif (( $(num_or "$media_err" 0) > 0 )); then
    verdict="Suspicious"
    message="Media/data integrity errors were counted. A backup is a good idea even though the drive still works."
    escalate $EXIT_WARN
  elif [[ $health_state == "UNKNOWN" && -z $temp$pct_used$spare$crit$media_err$poh ]]; then
    # $attrs itself is never empty: smartctl always prints its banner.
    verdict="Unknown"
    message="No SMART values could be read. The condition cannot be judged."
    escalate $EXIT_WARN
  else
    verdict="Healthy"
    message="The drive currently looks healthy and unremarkable."
  fi

  echo
  printf 'Condition: %s\n' "$verdict"
  echo "$message"
  echo
  echo "Key values:"
  echo "- SMART health: ${health_state}"
  [[ $st_status != "unknown" ]] && echo "- Latest self-test: $(selftest_status_text "$st_status")"
  [[ -n $temp      ]] && echo "- Temperature: ${temp}"
  [[ -n $pct_used  ]] && echo "- Wear (percentage used): ${pct_used}"
  [[ -n $spare     ]] && echo "- Available spare: ${spare}"
  [[ -n $spare_thr ]] && echo "- Spare threshold: ${spare_thr}"
  [[ -n $crit      ]] && echo "- Critical warning: ${crit}"
  [[ -n $media_err ]] && echo "- Media/data errors: ${media_err}"
  [[ -n $poh       ]] && echo "- Power-on hours: ${poh}"
  return 0
}

# SAS/SCSI has no attribute table, just single lines such as
# "Elements in grown defect list: 0". The grown defect list is the counterpart
# of ATA's reallocated sectors; "Percentage used endurance indicator" only
# exists on SAS SSDs.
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
    verdict="Critical"
    message="SMART reports a clear failure. Back up immediately and replace the drive."
    escalate $EXIT_CRIT
  elif [[ $health_state == "WARNING" ]]; then
    verdict="Suspicious"
    message="The drive reports a warning through its SMART status, for example about temperature. Action 1 shows the details."
    escalate $EXIT_WARN
  elif (( $(num_or "$defects" 0) > 0 )); then
    verdict="Suspicious"
    message="There are problem blocks. Not a total loss yet, but a backup and closer monitoring are advisable."
    escalate $EXIT_WARN
  elif [[ $st_status == "failed" ]]; then
    verdict="Suspicious"
    message="The most recent self-test did not finish without errors. Make a backup and keep an eye on the drive."
    escalate $EXIT_WARN
  elif (( $(num_or "$endurance" 0) >= 90 )); then
    verdict="Worn"
    message="The SSD has used up a lot of its rated life. It still works, but the end is approaching."
    escalate $EXIT_WARN
  elif [[ $health_state == "UNKNOWN" && -z $temp$defects$endurance$poh ]]; then
    # $attrs itself is never empty: smartctl always prints its banner.
    verdict="Unknown"
    message="No SMART values could be read. The condition cannot be judged."
    escalate $EXIT_WARN
  else
    verdict="Healthy"
    message="The drive currently looks healthy and unremarkable."
  fi

  echo
  printf 'Condition: %s\n' "$verdict"
  echo "$message"
  echo
  echo "Key values:"
  echo "- SMART health: ${health_state}"
  [[ $st_status != "unknown" ]] && echo "- Latest self-test: $(selftest_status_text "$st_status")"
  [[ -n $temp      ]] && echo "- Temperature: ${temp}"
  [[ -n $poh       ]] && echo "- Power-on hours: ${poh}"
  [[ -n $endurance ]] && echo "- Wear (percentage used endurance): ${endurance}"
  [[ -n $defects   ]] && echo "- Grown defects: ${defects}"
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

  # Remaining life lives in the NORMALISED value (VALUE column), not the raw one.
  wear="$(ata_val Wear_Leveling_Count "$attrs")"
  [[ -z $wear ]] && wear="$(ata_val Percent_Lifetime_Remain "$attrs")"
  [[ -z $wear ]] && wear="$(ata_val Media_Wearout_Indicator "$attrs")"
  [[ -z $wear ]] && wear="$(ata_val SSD_Life_Left "$attrs")"
  wear_num="$(num_value "$wear")"

  # smartctl -H still reports PASSED while only old-age attributes or single
  # values are below their threshold. So check the table itself as well.
  failing_pre="$(ata_failing_now pre "$attrs")"
  failing_old="$(ata_failing_now old "$attrs")"
  has_table="$(ata_has_rows "$attrs")"

  if [[ $health_state == "FAILED" ]]; then
    verdict="Critical"
    message="SMART reports a clear failure. Back up immediately and replace the drive."
    escalate $EXIT_CRIT
  elif [[ -n $failing_pre ]]; then
    verdict="Critical"
    message="A failure predictor is below its vendor threshold (${failing_pre}). Back up immediately and replace the drive."
    escalate $EXIT_CRIT
  elif (( $(num_or "$realloc" 0)    > 0 )) \
    || (( $(num_or "$realloc_ev" 0) > 0 )) \
    || (( $(num_or "$pending" 0)    > 0 )) \
    || (( $(num_or "$uncorr" 0)     > 0 )); then
    verdict="Suspicious"
    message="There are problem blocks. Not a total loss yet, but a backup and closer monitoring are advisable."
    escalate $EXIT_WARN
  elif [[ $st_status == "failed" ]]; then
    verdict="Suspicious"
    message="The most recent self-test did not finish without errors. Make a backup and keep an eye on the drive."
    escalate $EXIT_WARN
  elif [[ -n $failing_old ]]; then
    verdict="Suspicious"
    message="An old-age value is currently below its vendor threshold (${failing_old}). Check the cause; a backup is advisable."
    escalate $EXIT_WARN
  elif is_int "$wear_num" && (( wear_num < 20 )); then
    verdict="Heavily used"
    message="Remaining life is below 20 percent. The drive still works, but a replacement should be planned."
    escalate $EXIT_WARN
  elif [[ $health_state == "UNKNOWN" ]] && (( has_table == 0 )); then
    # $attrs itself is never empty: smartctl always prints its banner.
    verdict="Unknown"
    message="No SMART values could be read. The condition cannot be judged."
    escalate $EXIT_WARN
  else
    verdict="Healthy"
    message="The drive currently looks healthy and unremarkable."
  fi

  echo
  printf 'Condition: %s\n' "$verdict"
  echo "$message"
  echo
  echo "Key values:"
  echo "- SMART health: ${health_state}"
  [[ $st_status != "unknown" ]] && echo "- Latest self-test: $(selftest_status_text "$st_status")"
  [[ -n $temp       ]] && echo "- Temperature: ${temp} °C"
  [[ -n $poh        ]] && echo "- Power-on hours: ${poh}"
  [[ -n $wear_num   ]] && echo "- Remaining life (normalised): ${wear_num} %"
  [[ -n $realloc    ]] && echo "- Reallocated sectors: ${realloc}"
  [[ -n $realloc_ev ]] && echo "- Reallocated events: ${realloc_ev}"
  [[ -n $pending    ]] && echo "- Pending sectors: ${pending}"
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
  # smartctl prints the wear of SAS SSDs with -H, not with -A.
  [[ $family == "scsi" ]] && attrs+=$'\n'"$health_output"

  # A failed self-test belongs in the verdict itself. Otherwise
  # "Condition: Healthy" would sit right above a read failure in the log.
  selftest_log="$(smartctl_dev -l selftest 2>/dev/null || true)"
  # If the log cannot be read now, the state from the end of the test just
  # watched counts. An error found there must not get lost.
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
  echo "Latest self-test log:"
  selftest_log="$(strip_banner "$selftest_log")"
  if [[ -n $selftest_log ]]; then
    printf '%s\n' "$selftest_log"
  else
    echo "(no self-test log available)"
  fi
  return 0
}

# --- Arguments ---------------------------------------------------------------

parse_args() {
  while (( $# > 0 )); do
    case "$1" in
      -h|--help)    usage; exit $EXIT_OK ;;
      -V|--version) printf '%s %s\n' "$PROGNAME" "$VERSION"; exit $EXIT_OK ;;
      -d|--device)
        # Reject empty values too: with -d "$DISK" and an unset variable the
        # only drive present would otherwise be picked without asking.
        [[ -n ${2-} && -n ${2//[[:space:]]/} ]] || { err "$1 needs a device as its argument."; exit $EXIT_USAGE; }
        OPT_DEVICE="$2"; shift 2 ;;
      -a|--action)
        (( $# >= 2 )) || { err "$1 needs a number from 1 to 5."; exit $EXIT_USAGE; }
        case "$2" in
          1|2|3|4|5) OPT_ACTION="$2" ;;
          *) err "Invalid action: $2 (allowed: 1 to 5)"; exit $EXIT_USAGE ;;
        esac
        shift 2 ;;
      --) shift; break ;;
      -*) err "Unknown option: $1"; echo >&2; usage >&2; exit $EXIT_USAGE ;;
      *)  err "Unexpected argument: $1"; exit $EXIT_USAGE ;;
    esac
  done
}

# --- Main --------------------------------------------------------------------

main() {
  parse_args "$@"
  check_requirements
  select_device

  sel_proto="$(device_proto "$sel_dev" "$sel_tran")"

  if ! resolve_smart_access "$sel_dev"; then
    err "smartctl cannot talk to $(smart_target "$sel_dev") (not even with -d sat/nvme/scsi)."
    exit $EXIT_USAGE
  fi

  # What actually answers counts for more than the device name. "sata" is only
  # the default for devices without a TRAN value and gets corrected then.
  sel_family="$(detect_family "$SMART_INFO" "$sel_proto")"
  if [[ $sel_proto == "sata" && $sel_family != "ata" ]]; then
    sel_proto="$sel_family"
  fi

  echo
  printf 'Selected:     %s  %s  %s  (%s)\n' "$sel_dev" "$sel_size" "$sel_model" "$sel_tran"
  printf 'SMART target: %s\n' "$SMART_TARGET"
  printf 'Detected as:  %s\n' "$sel_proto"

  case "$sel_proto" in
    usb)
      echo
      warn "USB enclosures often pass SMART commands through only partially. Self-tests may fail or report wrong values."
      ;;
    other)
      echo
      warn "SMART data is usually not available for this transport type."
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

  # A request that was not carried out must not end as a success. A finding
  # about the drive (1 or 2) matters more, though, and stays the exit code.
  if (( ACTION_FAILED && RESULT_CODE == EXIT_OK )); then
    RESULT_CODE=$EXIT_USAGE
  fi

  exit "$RESULT_CODE"
}

main "$@"

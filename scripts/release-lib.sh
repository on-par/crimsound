# shellcheck shell=bash disable=SC2034
# What the release scripts share. Sourced, by macOS's bash 3.2: PROG is the script's name in its messages.
# Nothing here asks anything or opens a window: what is missing ends the script with a message.
{ set +x; } 2>/dev/null # `bash -x` would print the keychain's password and the key's ID
TEAM=Q7LB49TPBS
export PATH="$HOME/.blood/bin:$PATH" # as in the Makefile

say() { echo "$PROG: $*"; }
warn() { echo "$PROG: warning: $*" >&2; }
fail() {
    echo "$PROG: error: $*" >&2
    exit 1
}

# result KEY VALUE: a line for the summary. release.sh collects them in RELEASE_RESULTS, also of a run that fails later.
result() {
    echo "$1=$2"
    if [[ -n ${RELEASE_RESULTS:-} ]]; then echo "$1=$2" >>"$RELEASE_RESULTS"; fi
}

# limited SECONDS COMMAND...: ends it after that time, with status 142. A dialog that nobody answers would hold a release forever.
limited() { perl -e 'alarm shift; exec @ARGV or die "$ARGV[0]: $!\n"' "$@"; }

need_tools() {
    local tool
    for tool in "$@"; do command -v "$tool" >/dev/null || fail "$tool is missing. Run make setup, and install Xcode"; done
}

need_value() { [[ $# -ge 2 && -n $2 && $2 != -* ]] || fail "$1 needs a value"; }
check_version() { [[ -z $1 || $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "--version $1: it has to be X.Y.Z"; }
check_build() { [[ -z $1 || $1 =~ ^[1-9][0-9]*$ ]] || fail "the build number $1 has to be a whole number from 1"; }

# The number of commits up to HEAD: as in bundle.sh. A shallow clone would count too few.
next_build() {
    [[ $(git rev-parse --is-shallow-repository) == false ]] || fail "this clone is shallow, so its commits do not count the build: pass a build number"
    git rev-list --count HEAD || fail "git rev-list failed: pass a build number"
}

# The App Store Connect key from its file, unless the environment has all of it. Lines of NAME=value, of which only these
# three are taken. The file is not run: the shell would quote a bad line in its message, and export all the others.
load_asc_env() {
    local file=${CRIMSOUND_ASC_ENV:-$HOME/.appstoreconnect/ship-it.env} line name value
    if [[ -n ${ASC_KEY_ID:-} && -n ${ASC_ISSUER_ID:-} && -n ${ASC_KEY_PATH:-} ]]; then return; fi
    [[ -f $file ]] || return 0 # need_asc says what is missing
    [[ -r $file ]] || fail "$file cannot be read"
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line#export }
        name=${line%%=*} value=${line#*=}
        case $name in ASC_KEY_ID | ASC_ISSUER_ID | ASC_KEY_PATH) ;; *) continue ;; esac
        case $value in \"*\" | \'*\') value=${value:1:${#value}-2} ;; esac
        case $value in
            \~/*) value=$HOME/${value:2} ;;
            \$HOME/*) value=$HOME/${value:6} ;;
            \$\{HOME\}/*) value=$HOME/${value:8} ;;
        esac
        printf -v "$name" %s "$value"
    done <"$file"
}

need_asc() {
    local name missing=
    load_asc_env
    for name in ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_PATH; do [[ -n ${!name:-} ]] || missing="$missing $name"; done
    [[ -z $missing ]] || fail "not set:$missing. Set them, or put them in ~/.appstoreconnect/ship-it.env"
    [[ -r $ASC_KEY_PATH ]] || fail "the file that ASC_KEY_PATH names cannot be read"
}

# locked, unlocked or missing. `security show-keychain-info` would open a dialog for a locked one, this does not.
keychain_state() {
    osascript -l JavaScript - "$1" <<'JS' || fail "could not ask for the state of the keychain $1 (osascript: status $?)"
ObjC.import('Security')
ObjC.bindFunction('SecKeychainOpen', ['int', ['char *', 'void **']])
ObjC.bindFunction('SecKeychainGetStatus', ['int', ['void *', 'unsigned int *']])
function run(args) {
    const chain = Ref(), state = Ref()
    if ($.SecKeychainOpen(args[0], chain) || $.SecKeychainGetStatus(chain[0], state)) return 'missing'
    return state[0] & 1 ? 'unlocked' : 'locked'
}
JS
}

# The password goes through a pipe, as others can read a command's arguments.
unlock_keychain() {
    local quoted=${CRIMSOUND_KEYCHAIN_PASSWORD//\\/\\\\}
    quoted=${quoted//\"/\\\"}
    printf 'unlock-keychain -p "%s" "%s"\n' "$quoted" "$1" | security -i >/dev/null 2>&1 || warn "unlocking $1 failed (security: status $?)"
    [[ $(keychain_state "$1") == unlocked ]]
}

# find_keychain IDENTITY [KEYCHAIN...]: sets KEYCHAIN to the first that is open and has the identity: those named, then the
# user's search list. If only locked ones have it, one is unlocked with CRIMSOUND_KEYCHAIN_PASSWORD, or this fails.
find_keychain() {
    local identity=$1 chain state list locked=()
    shift
    export -n CRIMSOUND_KEYCHAIN_PASSWORD # for this script, not for the compilers it starts
    list=$(security list-keychains -d user) || fail "security list-keychains failed (status $?)"
    KEYCHAIN=
    while IFS= read -r chain; do
        [[ -n $chain ]] || continue
        state=$(keychain_state "$chain")
        [[ $state != missing ]] || continue
        [[ $(security find-identity -v -p codesigning "$chain") == *"$identity"* ]] || continue
        if [[ $state == unlocked ]]; then
            KEYCHAIN=$chain
            break
        fi
        locked+=("$chain")
    done < <(printf '%s\n' "$@"; sed 's/^ *"//; s/"$//' <<<"$list")
    if [[ -z $KEYCHAIN ]]; then
        [[ ${#locked[@]} -gt 0 ]] || fail "no valid certificate \"$identity\" in any keychain (security find-identity -v -p codesigning)"
        [[ -n ${CRIMSOUND_KEYCHAIN_PASSWORD:-} ]] || fail "\"$identity\" is only in a locked keychain, ${locked[0]}. Unlock it with security unlock-keychain, or set CRIMSOUND_KEYCHAIN_PASSWORD"
        unlock_keychain "${locked[0]}" || fail "${locked[0]} stays locked: CRIMSOUND_KEYCHAIN_PASSWORD does not open it"
        KEYCHAIN=${locked[0]}
    elif [[ ${#locked[@]} -gt 0 ]]; then
        say "${locked[0]} is locked: using the same certificate from $KEYCHAIN"
    fi
}

# Signs a copy of a small program: a key that codesign may only use after a dialog is found here, not after the build.
try_signing() { # IDENTITY FOLDER
    cp /usr/bin/true "$2/try"
    limited 30 codesign --force --sign "$1" --keychain "$KEYCHAIN" "$2/try" 2>"$2/try.log" || {
        local status=$?
        cat "$2/try.log" >&2
        fail "codesign cannot use \"$1\" from $KEYCHAIN without asking (status $status; 142 is a dialog nobody answered). See security set-key-partition-list"
    }
}

sha256() { shasum -a 256 "$1" | cut -d ' ' -f 1; }

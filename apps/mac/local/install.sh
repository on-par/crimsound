# What the setup.sh of local vocals and of stems have in common: they source it once they are in their folder, `$home`.
# What an interrupted run has downloaded is used by the next one.

intact() { [[ -f $1 ]] && echo "$2  $1" | shasum -a 256 -c - >/dev/null 2>&1; }
get() { curl --fail --silent --show-error --location --retry 3 --connect-timeout 30 --speed-limit 1000 --speed-time 60 "$@"; }
download() { # FILE SHA256 BYTES URL STEP
    local part=$1.part
    if intact "$1" "$2"; then return; fi
    if ! intact "$part" "$2"; then
        # One that is as long as it should be and still wrong cannot be continued.
        if [[ -f $part && $(wc -c <"$part") -ge $3 ]]; then rm "$part"; fi
        printf '%s\t%s\t%s\n' "$5" "$part" "$3"
        get --continue-at - --output "$part" "$4"
        if ! intact "$part" "$2"; then
            rm -f "$part"
            echo "$1 did not arrive intact." >&2
            exit 1
        fi
    fi
    mv "$part" "$1"
}

find_uv() {
    # uv installs Python and its packages. An app started from the Finder does not have Homebrew in its PATH.
    PATH=$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin
    if ! uv=$(command -v uv); then
        uv=$home/uv-aarch64-apple-darwin/uv
        if [[ ! -x $uv ]]; then
            from=https://github.com/astral-sh/uv/releases/download/0.9.27/uv-aarch64-apple-darwin.tar.gz
            get --output uv.tar.gz "$from"
            sum=$(get "$from.sha256")
            if ! intact uv.tar.gz "${sum%% *}"; then echo "uv did not arrive intact." >&2; exit 1; fi
            tar -xzf uv.tar.gz
            rm uv.tar.gz
        fi
    fi
    export UV_NO_CONFIG=1 UV_CACHE_DIR="$home/cache" UV_PYTHON_INSTALL_DIR="$home/python" UV_PYTHON_PREFERENCE=only-managed
}

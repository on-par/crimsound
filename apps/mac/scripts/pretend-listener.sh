#!/bin/bash
# Stands in for crimsound-listener in test-listener.sh. The first term says what it does. Its input is read to the end.
size=$(dd bs=1 count=4 2>/dev/null | od -An -tu4 | tr -d ' ')
terms=$(dd bs=1 count="$size" 2>/dev/null)
case ${terms%%$'\n'*} in
    talks) echo ready; echo "text four"; echo "text four bars"; cat >/dev/null; echo "text four bars at 92"; echo done ;;
    fetches) echo "fetch 0"; echo "fetch 43"; sleep 0.5; echo ready; cat >/dev/null ;;
    offline) echo "fetch 0"; echo "fail fetch"; exit 1 ;;
    dies) echo ready; echo "text four bars"; exit 9 ;;
    hangs) echo ready; sleep 60 ;;
    cannot) echo "fail speech"; exit 1 ;;
esac

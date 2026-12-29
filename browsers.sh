# shellcheck shell=bash
#
# lanting-pack-browser — sourced by setup.sh and uninstall.sh

# Prints the pid of each process that runs one of the files $@.
running() {
    local exe file pid
    for exe in /proc/[0-9]*/exe; do
        for file in "$@"; do
            if [ "$exe" -ef "$file" ]; then
                pid="${exe#/proc/}"
                echo "${pid%/exe}"
            fi
        done
    done
}

# Closes the browsers that run from the directory $1, which are those agents
# have open. The processes are looked up by what they run each time a signal
# is sent, so none that has the pid of one that ended gets it.
close_browsers() {
    local files=() pids=()
    mapfile -t files < <(find "$1" -type f \( -path '*/node/bin/node' -o -name chrome-headless-shell \))
    mapfile -t pids < <(running "${files[@]}")
    if [ "${#pids[@]}" -eq 0 ]; then
        return
    fi
    echo "[browser] closing the browsers agents have open"
    kill "${pids[@]}" 2> /dev/null || true
    for _ in $(seq 50); do
        sleep 0.1
        mapfile -t pids < <(running "${files[@]}")
        if [ "${#pids[@]}" -eq 0 ]; then
            return
        fi
    done
    kill -KILL "${pids[@]}" 2> /dev/null || true
}

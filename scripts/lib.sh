# Shared helpers sourced by build.sh and build_e57.sh. Do not execute directly.
# Kept in step with gdal-xcframework-builder/scripts/lib.sh run_dylibbundler.
# shellcheck shell=bash
# Run dylibbundler without ever letting it block on a prompt.
#
# When dylibbundler can't find a dependency it asks "Please specify the
# directory where this library is located" and reads stdin. With no
# terminal (CI, background jobs) every read hits EOF and it re-prompts
# forever, which once wrote a multi-GB log and filled the disk. So:
#   1. Walk the binary's dependency closure first and fail with the full
#      list of anything that won't resolve (absolute path missing, or an
#      @rpath/@loader_path name found in none of the search dirs).
#   2. As a backstop, answer any prompt that still appears with "quit",
#      which makes dylibbundler exit non-zero instead of looping.
#
# Usage: run_dylibbundler <binary> <dest_dir> <install_prefix> <search_dir>...
run_dylibbundler() {
    local binary="$1" dest="$2" prefix="$3"
    shift 3
    local search_dirs=("$@")

    local queue=("${binary}") missing=() seen=$'\n'
    while [ "${#queue[@]}" -gt 0 ]; do
        local file="${queue[0]}"
        queue=("${queue[@]:1}")
        local own_id dep resolved base dir rpaths
        own_id="$(otool -D "${file}" 2>/dev/null | sed -n 2p)"
        # Absolute LC_RPATH entries resolve @rpath/<sub/path> the way dyld
        # (and dylibbundler) would, e.g. @rpath/gdal.framework/... in PDAL.
        rpaths="$(otool -l "${file}" | awk '/cmd LC_RPATH/{getline; getline; print $2}' | grep '^/' || true)"
        while read -r dep; do
            [ -z "${dep}" ] && continue
            [ "${dep}" = "${own_id}" ] && continue
            case "${dep}" in /usr/lib/*|/System/*) continue ;; esac
            resolved=""
            case "${dep}" in
                @rpath/*|@loader_path/*|@executable_path/*)
                    base="${dep##*/}"
                    for dir in ${rpaths}; do
                        if [ -e "${dir}/${dep#@rpath/}" ]; then
                            resolved="${dir}/${dep#@rpath/}"
                            break
                        fi
                    done
                    if [ -z "${resolved}" ] && [ -e "$(dirname "${file}")/${dep#@loader_path/}" ]; then
                        resolved="$(dirname "${file}")/${dep#@loader_path/}"
                    fi
                    for dir in "${search_dirs[@]}" "$(dirname "${file}")"; do
                        [ -n "${resolved}" ] && break
                        if [ -e "${dir}/${base}" ]; then
                            resolved="${dir}/${base}"
                        fi
                    done
                    ;;
                *)
                    [ -e "${dep}" ] && resolved="${dep}"
                    ;;
            esac
            if [ -z "${resolved}" ]; then
                missing+=("${dep}  (needed by ${file##*/})")
                continue
            fi
            resolved="$(realpath "${resolved}")"
            case "${seen}" in
                *$'\n'"${resolved}"$'\n'*) ;;
                *) seen+="${resolved}"$'\n'
                   queue+=("${resolved}") ;;
            esac
        done < <(otool -L "${file}" | tail -n +2 | awk '{print $1}')
    done

    if [ "${#missing[@]}" -gt 0 ]; then
        echo "dylibbundler preflight: dependencies that do not resolve:" >&2
        printf '  %s\n' "${missing[@]}" >&2
        echo "Install/repair the owning Homebrew formula, or add its lib dir to" >&2
        echo "DYLIBBUNDLER_SEARCH_PATHS in config.sh." >&2
        exit 1
    fi

    local search_flags=() d
    for d in "${search_dirs[@]}"; do
        search_flags+=("-s" "${d}")
    done
    if ! printf 'quit\n' | dylibbundler -od -b -x "${binary}" \
            -d "${dest}" -p "${prefix}" "${search_flags[@]}"; then
        echo "dylibbundler failed (or asked for a missing library and was told to quit)" >&2
        exit 1
    fi
}

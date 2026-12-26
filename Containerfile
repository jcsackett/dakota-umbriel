# syntax=docker/dockerfile:1
# Bluefin Dakota (NVIDIA) + Umbriel + Noctalia
ARG BASE=ghcr.io/projectbluefin/dakota-nvidia:stable

# 1. Get the ready-made packages and their libraries from Fedora.
FROM registry.fedoraproject.org/fedora:45 AS fedora
RUN dnf -y install --nogpgcheck --repofrompath 'terra,https://repos.fyralabs.com/terra$releasever' terra-release \
 && dnf -y install patchelf file findutils gawk umbriel noctalia xdg-desktop-portal-umbriel
COPY <<'EOF' /collect.sh
#!/usr/bin/bash
set -euo pipefail
PRIV=/usr/lib/umbriel-desktop
FILES=/stage/files LIBS=/stage/libs
mkdir -p "$FILES$PRIV" "$LIBS"

rpm -ql "$@" | sort -u | while read -r f; do
  case "$f" in /usr/lib/.build-id*|/usr/share/doc/*|/usr/share/man/*) continue ;; esac
  if [[ -d $f && ! -L $f ]] || [[ ! -e $f && ! -L $f ]]; then continue; fi
  case "$f" in
    /usr/lib64/*.so*) cp -a "$f" "$FILES$PRIV/" ;;
    *) mkdir -p "$FILES$(dirname "$f")"; cp -a "$f" "$FILES$f" ;;
  esac
done

is_elf() { [[ -f $1 && ! -L $1 ]] && file -b "$1" | grep -q '^ELF.*dynamic'; }

# Every library those programs load, stored under the name they ask for.
find "$FILES" -type f | while read -r f; do
  if is_elf "$f"; then ldd "$f" | awk '$2 == "=>" && $3 ~ /^\// {print $1, $3}'; fi
done | sort -u | while read -r name path; do cp -L "$path" "$LIBS/$name"; done

# Look in the private folder first, then in Dakota's own libraries.
find "$FILES" "$LIBS" -type f | while read -r f; do
  if is_elf "$f"; then patchelf --set-rpath "$PRIV" "$f"; fi
done
EOF
RUN bash /collect.sh umbriel noctalia xdg-desktop-portal-umbriel

# 2. Inside Dakota, add only the libraries it lacks, then test the result.
FROM ${BASE} AS check
COPY --from=fedora /stage /stage
COPY <<'EOF' /check.sh
#!/usr/bin/bash
set -euo pipefail
export LC_ALL=C
PRIV=/usr/lib/umbriel-desktop
mkdir -p /out "$PRIV"
cp -a /stage/files/. /out/
cp -a /stage/files/usr/. /usr/

elves() {
  local f magic
  find /out -type f | while read -r f; do
    magic=$(head -c4 "$f" | od -An -tx1 | tr -d ' \n')
    if [[ $magic == 7f454c46 ]]; then echo "$f"; fi
  done
}

add() {
  case "$1" in
    ld-linux*|libc.so*|libm.so*|libpthread*|libdl.so*|librt.so*|libresolv*|libEGL*|libGL*|libgbm*|libpam*)
      echo "ERROR: Dakota's $1 is missing or too old for these packages" >&2; exit 1 ;;
  esac
  [[ -e /stage/libs/$1 ]] || { echo "ERROR: no copy of $1 available" >&2; exit 1; }
  [[ ! -e /out$PRIV/$1 ]] || { echo "ERROR: $1 still fails after bundling" >&2; exit 1; }
  echo "bundling $1"
  mkdir -p "/out$PRIV"
  cp -a "/stage/libs/$1" "/out$PRIV/$1"
  cp -a "/stage/libs/$1" "$PRIV/$1"
}

while :; do
  report=$(elves | while read -r f; do ldd "$f" 2>&1 || true; done)
  need=$( { sed -nE 's/^[[:space:]]*([^[:space:]]+) => not found.*/\1/p' <<<"$report"
            sed -nE 's/^.*: ([^ :]*\/)?([^\/ :]+): version .* not found.*/\2/p' <<<"$report"; } | sort -u)
  [[ -n $need ]] || break
  for lib in $need; do add "$lib"; done
done

umbriel --version
noctalia --version
test -e /usr/share/wayland-sessions/umbriel.desktop
test -e /usr/share/umbriel/config.toml
echo "All checks passed"
EOF
RUN ["/usr/bin/bash", "/check.sh"]

# 3. The final image: untouched Dakota plus the tested files.
FROM ${BASE}
COPY --from=check /out/ /

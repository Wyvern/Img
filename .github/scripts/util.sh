targets_from_env() {
  { set +x; } &>/dev/null
  targets=()
  if [[ -n "$TARGETS" ]]; then
    while IFS= read -r line; do
      targets+=("$line")
    done <<< "$TARGETS"
  fi
  { set -x; } &>/dev/null
}

waitfor() {
  { set +x; } &>/dev/null
  local file ready start=$SECONDS
  while :; do
    ready=1
    for file in "$@"; do
      [[ -f "$file" ]] || { ready=0; break; }
    done
    (( ready )) && break
    (( SECONDS - start >= 360 )) && {
          printf '\033[1;31mTimeout waiting for: \033[93m%s\033[0m\n' "$*" >&2
          exit 1
        }
    sleep 1
  done
  printf '\033[1;32mFinished waiting for: \033[93m%s\033[0m \033[1;32min %ds\033[0m\n' "$*" "$((SECONDS - start))"
  { set -x; } &>/dev/null
}

cr()
{
  cross build -q --profile src -Zbuild-std=std,panic_abort --target "$@" >/dev/null
}

docker_linker() {
  local linker="$1" image="$2" exec_cmd="$3" bsp="${4:-}" sdk_args=

  if [[ "$image" == vitasdk/vitasdk:* ]]; then
    sdk_args='-v "$PWD/.vitasdk:/usr/local/vitasdk" \
-e VITASDK=/usr/local/vitasdk'
  fi

  if [[ "$image" == devkitpro/devkitarm:* ]]; then
    sdk_args='-v "$PWD/.devkitpro:/opt/devkitpro" \
  -e DEVKITPRO=/opt/devkitpro'
  fi

  if [[ "$image" == *nuttx* ]]; then
    local staging="staging"
    [[ -n "$bsp" ]] && staging="$bsp"

    cat > "$linker" <<EOF
#!/bin/sh
exec docker run --rm -q \\
  -v "\$PWD:\$PWD" \\
  -w "\$PWD" \\
  --entrypoint /bin/bash \\
  "$image" \\
  -c 'exec $exec_cmd "\$@" -Wl,--start-group "\$PWD"/nuttx/$staging/*.a -Wl,--end-group' \\
  bash "\$@"
EOF
  else
    cat > "$linker" <<EOF
#!/bin/sh
exec docker run --rm -q \\
  -v "\$PWD:\$PWD" \\
  -w "\$PWD" \\
  ${sdk_args:+$sdk_args \\
  }${exec_cmd:+--entrypoint "$exec_cmd" \\
  }"$image" \\
  "\$@"
EOF
  fi

  chmod +x "$linker"
}


push_docker() (
  local dir="$1"
  local image="$2"
  local type="$3"

  if [[ $# -ne 3 || ! -d "$dir" || -z "$image" || -z "$type" ]]; then
    echo "Usage: push_docker <dir> <image:tag> <type>" >&2
    return 2
  fi

  local image_component="${image##*/}"
  if [[ "$image_component" != *:* || "${image_component##*:}" == "" ]]; then
    echo "Error: image must include a tag: $image" >&2
    return 2
  fi

  local repo="${image%:*}"
  local layer_type="application/vnd.wyvern.${type}.tar.zstd"
  local config_digest="sha256:44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a"
  local metadata size digest

  set -o pipefail

  # Pass 1: calculate the compressed archive size and digest.
  metadata=$(
    sudo tar --zstd -C "$dir" -cf - . |
      python3 -c '
import hashlib
import sys

h = hashlib.sha256()
size = 0

while True:
    chunk = sys.stdin.buffer.read(1024 * 1024)
    if not chunk:
        break
    h.update(chunk)
    size += len(chunk)

print(size, "sha256:" + h.hexdigest())
'
  ) || {
    echo "Error: failed to calculate archive size and digest" >&2
    return 1
  }

  read -r size digest <<< "$metadata"

  if [[ ! "$size" =~ ^[0-9]+$ || ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "Error: invalid archive size or digest" >&2
    return 1
  fi

  echo "Uploading $dir to $image ..."

  # Upload the empty OCI config blob.
  printf '{}' |
    oras blob push \
      --size 2 \
      "${repo}@${config_digest}" - || return 1

  # Pass 2: stream the archive directly to the registry.
  # ORAS verifies the content against the supplied digest.
  sudo tar --zstd -C "$dir" -cf - . |
    oras blob push \
      --size "$size" \
      "${repo}@${digest}" - || return 1

  # Publish the tagged OCI manifest.
  printf '{
  "schemaVersion": 2,
  "mediaType": "application/vnd.oci.image.manifest.v1+json",
  "config": {
    "mediaType": "application/vnd.oci.image.config.v1+json",
    "digest": "%s",
    "size": 2
  },
  "layers": [{
    "mediaType": "%s",
    "digest": "%s",
    "size": %s
  }]
}
' "$config_digest" "$layer_type" "$digest" "$size" |
    oras manifest push \
      --media-type application/vnd.oci.image.manifest.v1+json \
      "$image" -
)

zz() {
    local target="$1" zig_target="$2"
    time cargo s "$target" \
        --config "target.${target%.json}.linker='./zig-cc.sh'" \
        --config "target.${target%.json}.rustflags = ['-Clink-arg=--target=${zig_target}','-Clink-arg=-Wl,--icf=all']"
}

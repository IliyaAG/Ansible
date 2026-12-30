#!/usr/bin/env bash
# Download node_exporter for air-gapped installs: release archives (checksum verified) and,
# optionally, container images. Run it on a machine with internet access.
#
#   tools/node_exporter/build-offline-bundle.sh --version 1.13.1
#   tools/node_exporter/build-offline-bundle.sh --version 1.13.1 --arch amd64,arm64 --images
#   tools/node_exporter/build-offline-bundle.sh --version 1.13.1 --images --variant distroless
#
# Result (default directory: files/offline/node_exporter):
#   node_exporter-<version>.linux-<arch>.tar.gz    -> node_exporter_install_source: local
#   node-exporter-image-<tag>-<arch>.tar           -> node_exporter_image_archive_src
#   sha256sums.txt
set -euo pipefail

VERSION=""
ARCHES="amd64"
OUTPUT="files/offline/node_exporter"
IMAGES=0
VARIANT=""
REGISTRY_IMAGE="quay.io/prometheus/node-exporter"
BASE_URL="https://github.com/prometheus/node_exporter/releases/download"
ENGINE="${CONTAINER_ENGINE:-}"

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
  cat <<'EOF'

Options:
  --version VER    node_exporter version, without the leading v (required)
  --arch LIST      comma separated: amd64, arm64, armv7, ppc64le, s390x, riscv64 ... (default: amd64)
  --images         also save container images (needs docker or podman)
  --variant NAME   image variant, e.g. distroless
  --image NAME     image without tag (default: quay.io/prometheus/node-exporter).
                   The same name must be used for node_exporter_image on the hosts.
  --base-url URL   release mirror (default: GitHub)
  --output DIR     where to write the files
Environment: https_proxy is honoured. CONTAINER_ENGINE=podman forces podman.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="${2#v}"; shift 2 ;;
    --arch) ARCHES="$2"; shift 2 ;;
    --images) IMAGES=1; shift ;;
    --variant) VARIANT="$2"; shift 2 ;;
    --image) REGISTRY_IMAGE="$2"; shift 2 ;;
    --base-url) BASE_URL="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done
[ -n "$VERSION" ] || { echo "--version is required" >&2; usage >&2; exit 1; }

mkdir -p "$OUTPUT"
cd "$OUTPUT"
SUMS="$(mktemp)"
trap 'rm -f "$SUMS"' EXIT
curl -fsSL --retry 3 -o "$SUMS" "$BASE_URL/v$VERSION/sha256sums.txt"

for arch in ${ARCHES//,/ }; do
  file="node_exporter-$VERSION.linux-$arch.tar.gz"
  grep -q "  $file\$" "$SUMS" || { echo "No release file $file" >&2; exit 1; }
  echo ">> $file"
  curl -fsSL --retry 3 -o "$file" "$BASE_URL/v$VERSION/$file"
  grep "  $file\$" "$SUMS" | sha256sum -c -
done

if [ "$IMAGES" = 1 ]; then
  if [ -z "$ENGINE" ]; then
    if command -v docker >/dev/null 2>&1; then ENGINE=docker; else ENGINE=podman; fi
  fi
  tag="v$VERSION${VARIANT:+-$VARIANT}"
  for arch in ${ARCHES//,/ }; do
    case "$arch" in armv*) platform="linux/arm/${arch#arm}" ;; *) platform="linux/$arch" ;; esac
    echo ">> $REGISTRY_IMAGE:$tag ($platform)"
    "$ENGINE" pull -q --platform "$platform" "$REGISTRY_IMAGE:$tag"
    rm -f "node-exporter-image-$tag-$arch.tar"
    # Newer Docker keeps multi-platform images: save only the wanted platform
    if [ "$ENGINE" = docker ] && docker save --help | grep -q -- --platform; then
      docker save --platform "$platform" -o "node-exporter-image-$tag-$arch.tar" "$REGISTRY_IMAGE:$tag"
    else
      "$ENGINE" save -o "node-exporter-image-$tag-$arch.tar" "$REGISTRY_IMAGE:$tag"
    fi
  done
fi

find . -maxdepth 1 -type f \( -name 'node_exporter-*.tar.gz' -o -name 'node-exporter-image-*.tar' \) -printf '%f\n' \
  | sort | xargs sha256sum > sha256sums.txt
echo ">> Done: $(pwd)"
ls -lh

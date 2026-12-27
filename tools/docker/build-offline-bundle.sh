#!/usr/bin/env bash
# Build an offline Docker bundle (packages + repository metadata) for one target OS.
# Run it on any machine with internet access and docker (or podman). The packages are
# resolved inside a clean container of the target distribution, so dependencies match.
#
#   tools/docker/build-offline-bundle.sh --image ubuntu:24.04 --version 29.1.3
#   tools/docker/build-offline-bundle.sh --image rockylinux:9 --version 29.1.3 --rootless
#   tools/docker/build-offline-bundle.sh --image debian:12 --arch arm64 --output ./bundles
#
# Result: <output>/docker-<version>-<distro><release>-<arch>.tar.gz
# Use it with:  docker_install_method: offline
#               docker_offline_bundle_src: files/docker-29.1.3-ubuntu24.04-amd64.tar.gz
set -euo pipefail

IMAGE=""
VERSION=""
OUTPUT="./offline-bundles"
ARCH=""
ROOTLESS=0
CHANNEL="stable"
CA_CERT=""
ENGINE="${CONTAINER_ENGINE:-}"

usage() {
  sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
  cat <<'EOF'

Options:
  --image IMAGE      target OS image: ubuntu:24.04, debian:12, rockylinux:9, almalinux:9, fedora:42 ...
  --version VER      Docker Engine version (default: newest in the repository)
  --arch ARCH        amd64 | arm64 (default: the build machine's architecture)
  --rootless         also bundle docker-ce-rootless-extras and rootless prerequisites
  --channel CH       stable | test (default: stable)
  --ca-cert FILE     extra CA certificate to trust inside the build container (TLS-intercepting proxy)
  --output DIR       where to write the bundle (default: ./offline-bundles)
Environment: http_proxy / https_proxy / no_proxy are passed to the build container.
             CONTAINER_ENGINE=podman to force podman.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --image) IMAGE="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --rootless) ROOTLESS=1; shift ;;
    --channel) CHANNEL="$2"; shift 2 ;;
    --ca-cert) CA_CERT="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

[ -n "$IMAGE" ] || { echo "--image is required" >&2; usage; exit 1; }
if [ -z "$ENGINE" ]; then
  if command -v docker >/dev/null 2>&1; then ENGINE=docker; else ENGINE=podman; fi
fi
PLATFORM_ARGS=()
if [ -n "$ARCH" ]; then PLATFORM_ARGS=(--platform "linux/$ARCH"); fi

mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
if [ -n "$CA_CERT" ]; then cp "$CA_CERT" "$WORK/extra-ca.crt"; fi

cat > "$WORK/inside.sh" <<'INSIDE'
#!/bin/sh
set -eu
OUT=/work/bundle
mkdir -p "$OUT"
. /etc/os-release
PKGS="docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin"

if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  if [ -f /work/extra-ca.crt ]; then
    install -D -m 0644 /work/extra-ca.crt /usr/local/share/ca-certificates/extra-ca.crt
    echo "Acquire::https::CaInfo \"/usr/local/share/ca-certificates/extra-ca.crt\";" > /etc/apt/apt.conf.d/00extra-ca
    sed -i 's|http://|https://|g' /etc/apt/sources.list.d/*.sources /etc/apt/sources.list 2>/dev/null || true
  fi
  [ -n "${https_proxy:-}" ] && echo "Acquire::https::Proxy \"$https_proxy\";" > /etc/apt/apt.conf.d/00proxy
  [ -n "${http_proxy:-}" ] && echo "Acquire::http::Proxy \"$http_proxy\";" >> /etc/apt/apt.conf.d/00proxy
  apt-get update -q
  apt-get install -y -q --no-install-recommends ca-certificates curl dpkg-dev
  if [ -f /work/extra-ca.crt ]; then update-ca-certificates; rm -f /etc/apt/apt.conf.d/00extra-ca; fi
  DISTRO="$ID"; [ "$ID" = "raspbian" ] || { [ "$ID" = "ubuntu" ] || DISTRO=debian; }
  ARCH="$(dpkg --print-architecture)"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/$DISTRO/gpg" -o /etc/apt/keyrings/docker.asc
  cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/$DISTRO
Suites: ${VERSION_CODENAME}
Components: ${CHANNEL}
Architectures: $ARCH
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  apt-get update -q
  if [ -n "$DOCKER_VERSION" ]; then
    PKGS="docker-ce=5:${DOCKER_VERSION}* docker-ce-cli=5:${DOCKER_VERSION}* containerd.io docker-buildx-plugin docker-compose-plugin"
    [ "$ROOTLESS" = 1 ] && PKGS="$PKGS docker-ce-rootless-extras=5:${DOCKER_VERSION}*"
  else
    [ "$ROOTLESS" = 1 ] && PKGS="$PKGS docker-ce-rootless-extras"
  fi
  EXTRA="iptables"
  [ "$ROOTLESS" = 1 ] && EXTRA="$EXTRA uidmap dbus-user-session slirp4netns fuse-overlayfs acl"
  # Resolve exact versions, then download the full dependency closure (works on minimal servers)
  SPECS=""
  for p in $PKGS; do
    name="${p%%=*}"
    if [ "$name" != "$p" ]; then
      pattern="${p#*=}"
      ver="$(apt-cache madison "$name" | awk '{print $3}' | grep -E "^$(echo "$pattern" | sed 's/\*$//; s/[.+]/\\&/g')" | head -n1)"
      [ -n "$ver" ] || { echo "No version matching $p" >&2; exit 1; }
      SPECS="$SPECS $name=$ver"
    else
      SPECS="$SPECS $name"
    fi
  done
  DEPS="$(apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts --no-breaks \
            --no-replaces --no-enhances $(echo $SPECS | sed 's/=[^ ]*//g') $EXTRA | grep '^[a-zA-Z0-9]' | sort -u)"
  cd "$OUT"
  # shellcheck disable=SC2086
  apt-get download $SPECS
  for d in $DEPS; do
    case " $(echo $SPECS | sed 's/=[^ ]*//g') " in *" $d "*) continue ;; esac
    apt-get download "$d" 2>/dev/null || true
  done
  dpkg-scanpackages --multiversion . /dev/null > Packages
  gzip -9k Packages
  echo "${ID}${VERSION_ID}-${ARCH}" > /work/target
else
  PM=dnf; command -v dnf >/dev/null 2>&1 || PM=yum
  if [ -f /work/extra-ca.crt ]; then cp /work/extra-ca.crt /etc/pki/ca-trust/source/anchors/ && update-ca-trust extract; fi
  [ -n "${https_proxy:-}" ] && echo "proxy=${https_proxy}" >> /etc/dnf/dnf.conf
  $PM -y install dnf-plugins-core createrepo_c || $PM -y install 'dnf-command(download)' createrepo_c
  case "$ID" in
    fedora) DISTRO=fedora ;;
    rhel) DISTRO=rhel ;;
    *) DISTRO=centos ;;
  esac
  curl -fsSL "https://download.docker.com/linux/$DISTRO/docker-ce.repo" -o /etc/yum.repos.d/docker-ce.repo
  [ "$CHANNEL" = "test" ] && sed -i '/\[docker-ce-test\]/,/^\[/ s/enabled=0/enabled=1/' /etc/yum.repos.d/docker-ce.repo
  if [ -n "$DOCKER_VERSION" ]; then
    PKGS="docker-ce-${DOCKER_VERSION} docker-ce-cli-${DOCKER_VERSION} containerd.io docker-buildx-plugin docker-compose-plugin"
    [ "$ROOTLESS" = 1 ] && PKGS="$PKGS docker-ce-rootless-extras-${DOCKER_VERSION}"
  else
    [ "$ROOTLESS" = 1 ] && PKGS="$PKGS docker-ce-rootless-extras"
  fi
  EXTRA="iptables container-selinux python3-dnf-plugin-versionlock"
  [ "$ROOTLESS" = 1 ] && EXTRA="$EXTRA shadow-utils fuse-overlayfs slirp4netns acl"
  # shellcheck disable=SC2086
  $PM download --resolve --alldeps --destdir "$OUT" $PKGS $EXTRA
  createrepo_c "$OUT"
  echo "${ID}${VERSION_ID%%.*}-$(uname -m)" > /work/target
fi
chown -R "${HOST_UID:-0}:${HOST_GID:-0}" /work
INSIDE
chmod +x "$WORK/inside.sh"

echo ">> Resolving packages in $IMAGE ..."
"$ENGINE" run --rm "${PLATFORM_ARGS[@]}" --network host \
  -e DOCKER_VERSION="$VERSION" -e ROOTLESS="$ROOTLESS" -e CHANNEL="$CHANNEL" \
  -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
  -e http_proxy="${http_proxy:-${HTTP_PROXY:-}}" -e https_proxy="${https_proxy:-${HTTPS_PROXY:-}}" \
  -e no_proxy="${no_proxy:-${NO_PROXY:-}}" \
  -v "$WORK:/work" "$IMAGE" /work/inside.sh

TARGET="$(cat "$WORK/target")"
NAME="docker-${VERSION:-latest}-${TARGET}"
mv "$WORK/bundle" "$WORK/$NAME"
tar -C "$WORK" -czf "$OUTPUT/$NAME.tar.gz" "$NAME"
( cd "$OUTPUT" && sha256sum "$NAME.tar.gz" > "$NAME.tar.gz.sha256" )
echo ">> Bundle: $OUTPUT/$NAME.tar.gz ($(du -h "$OUTPUT/$NAME.tar.gz" | cut -f1))"

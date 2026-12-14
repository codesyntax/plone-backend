#!/usr/bin/env bash
#
# Build and push the custom UV-based base images used by the project images.
#
# The images produced are:
#   ${REGISTRY}/server-builder:uv-<python>${TAG_SUFFIX}
#   ${REGISTRY}/server-prod-config:uv-<python>${TAG_SUFFIX}
#
# Examples:
#   ./build-custom-images.sh
#   ./build-custom-images.sh --no-push
#   ./build-custom-images.sh --python 3.13 --python 3.14
#   PYTHON_VERSIONS="3.13 3.14" ./build-custom-images.sh
#   GHCR_USERNAME=me GHCR_TOKEN=ghp_xxx ./build-custom-images.sh
#
# Requirements:
#   - docker with the buildx plugin
#   - QEMU/binfmt if building for a non-native platform
#   - docker login to ghcr.io, or GHCR_USERNAME + GHCR_TOKEN
#
# The script refuses to run if skeleton/docker-entrypoint.sh still contains the
# unconditional find/chown, so it cannot accidentally build an upstream image.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

REGISTRY="${REGISTRY:-ghcr.io/codesyntax/plone-backend}"
TAG_SUFFIX="${TAG_SUFFIX:--cs1}"
PLATFORMS="${PLATFORMS:-}"
PUSH="${PUSH:-1}"
NO_CACHE="${NO_CACHE:-1}"
PULL="${PULL:-1}"
BUILDER="${BUILDER:-}"
DRY_RUN=0

python_versions=()

usage() {
  cat <<'EOF'
Usage: build-custom-images.sh [options]

Options:
  --push / --no-push        Push images (default: push)
  --no-cache / --cache      Disable/enable the build cache (default: no cache)
  --pull / --no-pull        Always pull the base image (default: pull)
  --platform <platforms>    Comma-separated build platforms
                            (default: linux/amd64,linux/arm64 when pushing,
                            host platform when not pushing)
  --python <version>        Python version to build; repeat for multiple
                            (default: 3.13, or PYTHON_VERSIONS from the environment)
  --registry <registry>     Image registry and prefix
                            (default: ghcr.io/codesyntax/plone-backend)
  --tag-suffix <suffix>     Tag suffix (default: -cs1)
  --builder <name>          Optional docker buildx builder name
  --dry-run                 Print commands without running them
  -h, --help                Show this help

Environment:
  REGISTRY, TAG_SUFFIX, PYTHON_VERSIONS, PLATFORMS, PUSH, NO_CACHE, PULL,
  BUILDER, GHCR_USERNAME, GHCR_TOKEN
EOF
}

while (($#)); do
  case "$1" in
    --push) PUSH=1 ;;
    --no-push) PUSH=0 ;;
    --no-cache) NO_CACHE=1 ;;
    --cache) NO_CACHE=0 ;;
    --pull) PULL=1 ;;
    --no-pull) PULL=0 ;;
    --platform) PLATFORMS="${2:?--platform requires a value}"; shift ;;
    --python) python_versions+=("${2:?--python requires a value}"); shift ;;
    --registry) REGISTRY="${2:?--registry requires a value}"; shift ;;
    --tag-suffix) TAG_SUFFIX="${2:?--tag-suffix requires a value}"; shift ;;
    --builder) BUILDER="${2:?--builder requires a value}"; shift ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

REGISTRY="${REGISTRY%/}"
if [[ -n "$TAG_SUFFIX" && "$TAG_SUFFIX" != -* ]]; then
  TAG_SUFFIX="-$TAG_SUFFIX"
fi

if ((${#python_versions[@]} == 0)); then
  if [[ -n "${PYTHON_VERSIONS:-}" ]]; then
    read -r -a python_versions <<< "$PYTHON_VERSIONS"
  else
    python_versions=(3.13)
  fi
fi

if ((${#python_versions[@]} == 0)); then
  echo "ERROR: no Python version to build." >&2
  exit 1
fi

# Guard against building the upstream, unconditional find/chown.
if grep -q '^  find /data -not -user plone' skeleton/docker-entrypoint.sh; then
  echo "ERROR: skeleton/docker-entrypoint.sh still contains the unconditional find/chown." >&2
  echo "Switch to a branch with the ownership fast-path fix before building." >&2
  exit 1
fi

command -v docker >/dev/null 2>&1 || {
  echo "ERROR: docker is not installed or not in PATH." >&2
  exit 1
}

docker buildx version >/dev/null 2>&1 || {
  echo "ERROR: the docker buildx plugin is required." >&2
  exit 1
}

if [[ -z "$PLATFORMS" ]]; then
  if [[ "$PUSH" == "1" ]]; then
    PLATFORMS="linux/amd64,linux/arm64"
  else
    case "$(uname -m)" in
      x86_64|amd64) PLATFORMS="linux/amd64" ;;
      aarch64|arm64) PLATFORMS="linux/arm64" ;;
      *)
        echo "ERROR: cannot determine the host platform; use --platform." >&2
        exit 1
        ;;
    esac
  fi
fi

if [[ "$PUSH" == "0" && "$PLATFORMS" == *,* ]]; then
  echo "ERROR: --no-push cannot load multiple platforms into the local image store." >&2
  echo "Use --platform linux/amd64 (or the host platform), or use --push." >&2
  exit 1
fi

# Multi-platform builds need a container-based buildx builder; the default
# docker driver can only build for the host platform.
if [[ "$PLATFORMS" == *,* && -z "$BUILDER" ]]; then
  current_driver="$(docker buildx inspect --bootstrap 2>/dev/null | awk -F': *' '/^Driver:/ {print $2; exit}')"
  if [[ "$current_driver" == "docker" ]]; then
    BUILDER="plone-custom-builder"
    if [[ "$DRY_RUN" == "1" ]]; then
      echo "==> Would use/create buildx builder '$BUILDER' for multi-platform builds"
    else
      if ! docker buildx inspect "$BUILDER" >/dev/null 2>&1; then
        echo "==> Creating buildx builder '$BUILDER' (docker-container driver)"
        docker buildx create --name "$BUILDER" --driver docker-container >/dev/null
      fi
      docker buildx inspect "$BUILDER" --bootstrap >/dev/null
    fi
  fi
fi

if [[ -n "$BUILDER" && "$DRY_RUN" == "0" ]] && ! docker buildx inspect "$BUILDER" >/dev/null 2>&1; then
  echo "ERROR: buildx builder '$BUILDER' not found." >&2
  exit 1
fi

if [[ "$PLATFORMS" == *arm64* && "$(uname -m)" != "aarch64" && ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]]; then
  echo "WARNING: arm64 emulation does not appear to be registered on this host." >&2
  echo "The arm64 build may fail. Install qemu-user-static/binfmt or use --platform linux/amd64." >&2
fi

if [[ "$PUSH" == "1" ]]; then
  if [[ -n "${GHCR_TOKEN:-}" ]]; then
    if [[ -z "${GHCR_USERNAME:-}" ]]; then
      echo "ERROR: GHCR_USERNAME is required when GHCR_TOKEN is set." >&2
      exit 1
    fi
    if [[ "$DRY_RUN" == "1" ]]; then
      echo "==> Would log in to ghcr.io as ${GHCR_USERNAME}"
    else
      echo "==> Logging in to ghcr.io as ${GHCR_USERNAME}"
      printf '%s' "$GHCR_TOKEN" | docker login ghcr.io --username "$GHCR_USERNAME" --password-stdin
    fi
  else
    echo "NOTE: make sure you are logged in to ghcr.io (docker login ghcr.io)."
  fi
fi

buildx_args=()
if [[ -n "$BUILDER" ]]; then
  buildx_args+=(--builder "$BUILDER")
fi

build_image() {
  local dockerfile="$1"
  local tag="$2"
  local python_version="$3"

  local -a cmd=(
    docker buildx build
    "${buildx_args[@]}"
    --file "$dockerfile"
    --build-arg "PYTHON_VERSION=$python_version"
    --platform "$PLATFORMS"
    --tag "$tag"
  )

  [[ "$NO_CACHE" == "1" ]] && cmd+=(--no-cache)
  [[ "$PULL" == "1" ]] && cmd+=(--pull)

  if [[ "$PUSH" == "1" ]]; then
    cmd+=(--push)
  else
    cmd+=(--load)
  fi

  cmd+=(.)

  echo
  echo "==> Building $tag"
  echo "    platforms: $PLATFORMS, python: $python_version"

  if [[ "$DRY_RUN" == "1" ]]; then
    printf '    '
    printf '%q ' "${cmd[@]}"
    printf '\n'
  else
    "${cmd[@]}"
  fi
}

for python_version in "${python_versions[@]}"; do
  build_image \
    Dockerfile.builder \
    "${REGISTRY}/server-builder:uv-${python_version}${TAG_SUFFIX}" \
    "$python_version"

  build_image \
    Dockerfile.prod \
    "${REGISTRY}/server-prod-config:uv-${python_version}${TAG_SUFFIX}" \
    "$python_version"
done

echo
echo "Done."
for python_version in "${python_versions[@]}"; do
  echo "  ${REGISTRY}/server-builder:uv-${python_version}${TAG_SUFFIX}"
  echo "  ${REGISTRY}/server-prod-config:uv-${python_version}${TAG_SUFFIX}"
done

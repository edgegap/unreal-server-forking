#!/bin/bash
# Build, cook and package the ForkProof Linux dedicated server inside Epic's
# development container image. Run on a Linux Docker host (WSL is fine) that is
# logged in to ghcr.io with a GitHub account linked to an Epic account.
# Usage: ./build-server.sh [path-to-ForkProof-project]   -> ./Packaged/LinuxServer
set -euo pipefail
IMG=${UE_IMAGE:-ghcr.io/epicgames/unreal-engine:dev-slim-5.8.4}
SRC=$(realpath "${1:-$(dirname "$0")/ForkProof}")
OUT=$(realpath "$(dirname "$0")")/Packaged

docker volume create forkproof-work >/dev/null
docker volume create forkproof-zen >/dev/null
# Copy the project into a volume: building straight from a Windows mount is slow.
docker run --rm -u root -v forkproof-work:/work -v "$SRC":/src:ro "$IMG" \
  bash -c 'rm -rf /work/ForkProof && cp -r /src /work/ForkProof && chown -R 1000:1000 /work'

docker run --rm -v forkproof-work:/work -v forkproof-zen:/home/ue4/.config/Epic "$IMG" \
  /home/ue4/UnrealEngine/Engine/Build/BatchFiles/RunUAT.sh BuildCookRun \
    -project=/work/ForkProof/ForkProof.uproject -platform=Linux \
    -server -noclient -serverplatform=Linux -serverconfig=Development \
    -build -cook -stage -pak -archive -archivedirectory=/work/Packaged \
    -nop4 -utf8output -unattended -UbtArgs=-NoUBA

rm -rf "$OUT" && mkdir -p "$OUT"
docker run --rm -u root -v forkproof-work:/work -v "$OUT":/out "$IMG" \
  bash -c 'cp -r /work/Packaged/LinuxServer /out/ && chown -R '"$(id -u):$(id -g)"' /out'
echo "Packaged server: $OUT/LinuxServer"

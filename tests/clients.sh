#!/usr/bin/env bash
# Optional real clients. Caller supplies a private Docker config with verified
# plugins, Testcontainers Python interpreter and Dev Containers CLI.
set -eu
unset DOCKER_CONTEXT
export DOCKER_BUILDKIT=0 COMPOSE_BAKE=false
cd "$1"
mkdir project dev dev/.devcontainer
cd project
cat >compose.yaml <<'YAML'
name: wave4
services:
  web:
    build: .
    command: [sh, -c, 'echo served > /data/index.html; echo ready; while :; do printf "HTTP/1.0 200 OK\r\n\r\n" | cat - /data/index.html | nc -l -p 8080 >/dev/null; done']
    healthcheck:
      test: [CMD, wget, -qO-, 'http://127.0.0.1:8080']
      interval: 1s
      timeout: 3s
      retries: 5
    ports: ['127.0.0.1:18761:8080']
    volumes: ['pages:/data']
  client:
    image: alpine:3.20
    env_file: ./vars
    depends_on:
      web:
        condition: service_healthy
    command: [sh, -c, 'echo "$$WORD"; exec sleep 600']
volumes:
  pages: {}
YAML
echo WORD=hello >vars
printf 'FROM alpine:3.20\nRUN echo built >/built\n' >Dockerfile
docker compose version
docker buildx version
docker build -t client-test .
docker compose up -d --build
docker compose ps
docker compose logs
test "$(curl -fsS --max-time 5 http://127.0.0.1:18761/)" = served
docker compose exec -T web grep built /built
docker compose exec -T client sh -ec 'test "$WORD" = hello; echo "$WORD"; wget -qO- http://web:8080'
docker compose restart client
docker compose down -v
! docker volume inspect wave4_pages >/dev/null 2>&1 || exit 1
RYUK_RECONNECTION_TIMEOUT=2s "$LINACK_TC_PYTHON" - <<'PY'
import docker, time
from testcontainers.core.container import DockerContainer, Reaper
with DockerContainer('alpine:3.20').with_command('sleep 90') as c:
    assert Reaper._socket is not None
    print('Ryuk ACK:', Reaper._socket is not None)
    print(c.exec('echo testcontainers-ok').output.decode().strip())
orphan = DockerContainer('alpine:3.20').with_command('sleep 90').start()
target = orphan.get_wrapped_container().id
Reaper._socket.close()
api = docker.from_env()
for _ in range(100):
    try:
        api.containers.get(target)
    except docker.errors.NotFound:
        print('Ryuk removed orphan')
        break
    time.sleep(.2)
else:
    raise AssertionError('Ryuk did not reap the orphan')
PY
cd ../dev
echo '{"name":"test","image":"alpine:3.20","postCreateCommand":"echo dev-ok"}' >.devcontainer/devcontainer.json
"$LINACK_DEVCONTAINER" up --workspace-folder "$PWD" --buildkit never
"$LINACK_DEVCONTAINER" exec --workspace-folder "$PWD" echo devcontainer-ok
docker rm -f "$(docker ps -q --filter label=devcontainer.local_folder="$PWD")"

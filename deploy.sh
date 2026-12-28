#!/bin/bash

set -e

COLOR_YELLOW='\033[1;33m'
COLOR_GREEN='\033[1;32m'
COLOR_RED='\033[1;31m'
NO_COLOR='\033[0m'

if [ -f /opt/project_folder ]; then
  PROJECT_FOLDER=$(cat /opt/project_folder)
else
  echo -e "${COLOR_YELLOW}Project folder not set, using current directory${NO_COLOR}"
  PROJECT_FOLDER=$(pwd)
fi

# docker-ingress-routing-daemon (dird) keeps the callers' real addresses. It turns off swarm's address rewrite for all
# services on its --tcp-ports, but gives a route back only to the containers of its --services (all, if not set). On a
# shared port, a service that it leaves out gets the requests and its answers never arrive.
return_route_set() { # <service> <port>
  local word option="" services="" ports=""
  for word in $(ps -eo args= | grep -E '(dird|docker-ingress-routing-daemon) .*--install' | grep -v grep | head -1); do
    case "$word" in
      --*) option="$word" ;;
      *)
        case "$option" in
          --services) services+=",$word" ;;
          --tcp-ports | --udp-ports) ports+=",$word" ;;
        esac
        ;;
    esac
  done
  [[ -z "$services" || "$services," == *",$1,"* || (-n "$ports" && "$ports," != *",$2,"*) ]]
}

# True when anything answers on the port. By the server's own IPv4 address, like a caller: localhost takes another path.
port_answers() { # <port>
  local address
  address=$(hostname -I | awk '{ print $1 }')
  for _ in $(seq 6); do
    curl --silent --output /dev/null --max-time 5 -H "Host: ${HOST:-localhost}" "http://$address:$1/healthcheck/" && return 0
    sleep 2
  done
  return 1
}

cd $PROJECT_FOLDER

# Check if $1 is a ref if so pull it
if [ -n "$1" ]; then
  eval "$(ssh-agent -s)"
  ssh-add ~/.ssh/github || echo  -e "${COLOR_YELLOW}SSH Key ~/.ssh/github not found${NO_COLOR}"

  git fetch
  if git show-ref --verify --quiet "refs/remotes/origin/$1"; then
    git checkout -B "$1" "origin/$1"
    git pull --ff-only
  else
    git checkout "$1"
    echo -e "${COLOR_YELLOW}Checked out '$1' in detached HEAD state; skipping 'git pull'.${NO_COLOR}"
  fi
fi

# Only pull if we're on a branch (not in detached HEAD)
if git symbolic-ref -q HEAD > /dev/null; then
  git pull --recurse-submodules
fi

set -a
source .env
set +a

RENDERED_SWARM_COMPOSE_FILE=/tmp/.swarm.docker-compose.rendered.yml

# The code is mounted into the containers, so swarm can't tell when only the code changed. A stack file that puts
# RELEASE_ID in a service's environment gets that service's containers replaced on every deploy.
RELEASE_ID="$(git rev-parse --short HEAD)-$(date +%s)"
export RELEASE_ID

docker stack config -c base/swarm.docker-compose.yml -c swarm.docker-compose.yml > "$RENDERED_SWARM_COMPOSE_FILE"

docker compose -f "$RENDERED_SWARM_COMPOSE_FILE" pull

if ! grep -q "$RELEASE_ID" "$RENDERED_SWARM_COMPOSE_FILE"; then
  # Older stack files: the containers are replaced by a separate restart, so there is nothing to wait for.
  docker stack deploy -c "$RENDERED_SWARM_COMPOSE_FILE" "$STACK_NAME" --with-registry-auth -d
else
  SERVER="${STACK_NAME}_server"

  # A port held by the running container (mode: host) can't be handed over to swarm (mode: ingress) while that
  # container is up: swarm fails to publish it and the site stays down. Stop it first. Happens once per stack.
  SWITCHING_PORT=false
  if docker service inspect "$SERVER" --format '{{range .Endpoint.Ports}}{{.PublishMode}} {{end}}' 2>/dev/null | grep -q host \
    && ! awk '/^  [^ ]/ { in_server = ($1 == "server:") } in_server' "$RENDERED_SWARM_COMPOSE_FILE" | grep -q 'mode: host'; then
    if ! return_route_set "$SERVER" "$SERVER_PORT"; then
      echo -e "${COLOR_RED}Not deployed; the running version was left alone.${NO_COLOR}"
      echo "docker-ingress-routing-daemon runs here for other services only, so answers from $SERVER on a shared port"
      echo "would get lost. Remove --services from its command, so that it covers every service, and deploy again."
      echo "Until then, deploy the last good version again, so that the code on disk matches what is running."
      exit 1
    fi
    echo -e "${COLOR_YELLOW}Moving $SERVER to a shared port: it is down until the new container is ready (this once)${NO_COLOR}"
    SWITCHING_PORT=true
    docker service scale --detach "$SERVER=0"
    for _ in $(seq 60); do
      docker ps -q --filter "label=com.docker.swarm.service.name=$SERVER" | grep -q . || break
      sleep 1
    done
  fi

  # Waits until every service has settled. The limit is for one that never does, like one with no node to run on.
  DEPLOY_STATUS=0
  timeout "${DEPLOY_TIMEOUT:-900}" docker stack deploy -c "$RENDERED_SWARM_COMPOSE_FILE" "$STACK_NAME" \
    --with-registry-auth --detach=false || DEPLOY_STATUS=$?

  if [ "$SWITCHING_PORT" = true ]; then
    timeout "${DEPLOY_TIMEOUT:-900}" docker service scale "$SERVER=1" || DEPLOY_STATUS=$?
    if [ "$DEPLOY_STATUS" -eq 0 ] && ! port_answers "$SERVER_PORT"; then
      echo -e "${COLOR_RED}$SERVER is healthy, but port $SERVER_PORT doesn't answer. Going back to its own port.${NO_COLOR}"
      TARGET=$(docker service inspect "$SERVER" --format '{{(index .Spec.EndpointSpec.Ports 0).TargetPort}}')
      docker service scale "$SERVER=0"
      docker service update --detach --publish-rm "$TARGET" \
        --publish-add "mode=host,published=$SERVER_PORT,target=$TARGET" "$SERVER"
      timeout "${DEPLOY_TIMEOUT:-900}" docker service scale "$SERVER=1"
      echo -e "${COLOR_RED}The new version is running, but its deploys still have a gap: the port couldn't be shared.${NO_COLOR}"
      exit 1
    fi
  fi

  # Docker also exits 0 when it gave up on the new containers and kept the old ones, so ask each service.
  for SERVICE in server worker beat; do
    STATE=$(docker service inspect "${STACK_NAME}_$SERVICE" \
      --format '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}' 2>/dev/null) || continue
    case "$STATE" in
      paused | rollback_*)
        echo -e "${COLOR_RED}The new $SERVICE never got healthy ($STATE); the old one was kept.${NO_COLOR}"
        docker service ps "${STACK_NAME}_$SERVICE" --no-trunc --format '{{.Name}} {{.CurrentState}} {{.Error}}' | head -5
        DEPLOY_STATUS=1
        ;;
    esac
  done

  if [ "$DEPLOY_STATUS" -ne 0 ]; then
    echo -e "${COLOR_RED}Deployment failed.${NO_COLOR}"
    # The new code is already on disk, and the old container would load it if it restarted.
    echo "Deploy the last good version again, so that the code on disk matches what is running."
    exit 1
  fi
fi

echo -e "${COLOR_GREEN}Deployment successful.${NO_COLOR}"

echo "Run 'docker service ls' to check the services"
echo "Run shell <service_name> [optional] <command> to attach to a service"

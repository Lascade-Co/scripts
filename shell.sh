#!/bin/bash

set -e

PROG=$(basename "$0")

usage() {
  cat <<EOF
Usage: $PROG <service_name> [command] [args...]
       $PROG -h | --help

Commands:
  shell                   Interactive bash shell in the container (default)
  run <command>           Run a command in the container
  logs [tail_lines]       Follow the service's docker logs (default: 100)
  access-logs [tail]      Follow gunicorn's access log in the container (default: 100)
  error-logs [tail]       Follow gunicorn's error log in the container (default: 100)
  restart                 Restart the service, with no gap where its settings allow it
  scale <replicas>        Scale the service to the given replica count

Gunicorn writes access.log and error.log to a volume inside the container, so they
do not appear in 'logs'; access-logs and error-logs read them where they are written.

Environment:
  STACK_NAME              Stack to act on. Defaults to the first stack docker lists.

Examples:
  $PROG server
  $PROG server run python manage.py showmigrations
  $PROG server access-logs 500
  $PROG celery logs
EOF
}

case "${1:-}" in
  -h | --help)
    usage
    exit 0
    ;;
  "")
    usage
    exit 1
    ;;
esac

SERVICE_NAME="$1"
COMMAND="${2:-shell}"

# Get stack name from environment or use first stack
if [ -z "$STACK_NAME" ]; then
  STACK_NAME=$(docker stack ls --format "{{.Name}}" | head -n 1)
  if [ -z "$STACK_NAME" ]; then
    echo "No Docker stacks found and STACK_NAME environment variable not set."
    exit 1
  fi
  echo "Using stack: $STACK_NAME"
fi

FULL_SERVICE_NAME="${STACK_NAME}_${SERVICE_NAME}"

# Verify service exists
if ! docker service inspect "$FULL_SERVICE_NAME" &> /dev/null; then
  echo "Service '$FULL_SERVICE_NAME' not found."
  exit 1
fi

# Resolve one running task of the service to a container id on this node, asking which
# when the service has more than one.
resolve_container() {
  # Find running tasks for the service
  mapfile -t TASK_LINES < <(docker service ps "$FULL_SERVICE_NAME" \
    --filter "desired-state=running" \
    --format "{{.ID}}|{{.Node}}|{{.Name}}" \
    --no-trunc)

  if [ ${#TASK_LINES[@]} -eq 0 ]; then
    echo "No running tasks found for service '$FULL_SERVICE_NAME'."
    exit 1
  fi

  # If multiple tasks, let user select one
  if [ ${#TASK_LINES[@]} -gt 1 ]; then
    echo "Multiple tasks found for service '$FULL_SERVICE_NAME'. Select one:"
    PS3="Enter the number of the task to connect to: "

    # Create display array for selection
    DISPLAY_OPTIONS=()
    for line in "${TASK_LINES[@]}"; do
      TASK_ID=$(echo "$line" | cut -d'|' -f1)
      NODE_NAME=$(echo "$line" | cut -d'|' -f2)
      TASK_NAME=$(echo "$line" | cut -d'|' -f3)
      DISPLAY_OPTIONS+=("$TASK_NAME (Node: $NODE_NAME)")
    done

    select choice in "${DISPLAY_OPTIONS[@]}"; do
      if [ -n "$choice" ]; then
        # Get the index of selected option (REPLY is 1-based)
        SELECTED_INDEX=$((REPLY - 1))
        SELECTED_LINE="${TASK_LINES[$SELECTED_INDEX]}"
        break
      else
        echo "Invalid selection."
      fi
    done
  else
    SELECTED_LINE="${TASK_LINES[0]}"
  fi

  TASK_ID=$(echo "$SELECTED_LINE" | cut -d'|' -f1)

  # Get container ID from the task
  CONTAINER_ID=$(docker inspect "$TASK_ID" \
    --format "{{.Status.ContainerStatus.ContainerID}}" 2>/dev/null)

  if [ -z "$CONTAINER_ID" ]; then
    echo "Could not find container ID for task."
    exit 1
  fi
}

if [ "$COMMAND" == "shell" ] || [ "$COMMAND" == "run" ]; then
  resolve_container

  if [ "$COMMAND" == "shell" ]; then
    docker exec -it "$CONTAINER_ID" /bin/bash
  elif [ "$COMMAND" == "run" ]; then
    if [ -z "$3" ]; then
      echo "Usage: $PROG <service_name> run <command>"
      exit 1
    fi
    docker exec "$CONTAINER_ID" "${@:3}"
  fi

elif [ "$COMMAND" == "logs" ]; then
  TAIL_LINES="${3:-100}"
  docker service logs --timestamps --no-task-ids --tail "$TAIL_LINES" --follow "$FULL_SERVICE_NAME" | \
    sed -E 's/^([0-9]{4}-[0-9]{2}-[0-9]{2})T([0-9]{2}:[0-9]{2}:[0-9]{2})\.[0-9]+Z /\1 \2 /' | sort -k1
elif [ "$COMMAND" == "access-logs" ] || [ "$COMMAND" == "error-logs" ]; then
  TAIL_LINES="${3:-100}"

  if ! [[ "$TAIL_LINES" =~ ^[0-9]+$ ]]; then
    echo "Error: tail lines must be a valid number"
    exit 1
  fi

  if [ "$COMMAND" == "access-logs" ]; then
    LOG_FILE="access.log"
  else
    LOG_FILE="error.log"
  fi

  resolve_container

  # The folder is read inside the container so it follows GUNICORN_LOGS_FOLDER wherever
  # the service sets it, rather than hardcoding the default here.
  docker exec "$CONTAINER_ID" sh -c \
    "exec tail -n $TAIL_LINES -f \"\${GUNICORN_LOGS_FOLDER:-/var/log/gunicorn}/$LOG_FILE\""

elif [ "$COMMAND" == "restart" ]; then
  # A service that starts its new task first, and publishes no port straight on the host (two tasks
  # can't share one), can be replaced with no gap: swarm keeps the old task serving until the new one
  # is healthy. Everything else, like beat, which must never run twice, is stopped before it starts.
  UPDATE_ORDER=$(docker service inspect "$FULL_SERVICE_NAME" \
    --format '{{if .Spec.UpdateConfig}}{{.Spec.UpdateConfig.Order}}{{end}}')
  HOST_PORTS=$(docker service inspect "$FULL_SERVICE_NAME" \
    --format '{{if .Endpoint.Ports}}{{range .Endpoint.Ports}}{{if eq (print .PublishMode) "host"}}{{.PublishedPort}} {{end}}{{end}}{{end}}')
  REPLICAS=$(docker service inspect "$FULL_SERVICE_NAME" \
    --format '{{if .Spec.Mode.Replicated}}{{.Spec.Mode.Replicated.Replicas}}{{end}}')

  if [ "$UPDATE_ORDER" == "start-first" ] && [ -z "$HOST_PORTS" ] && [ "${REPLICAS:-1}" != "0" ]; then
    echo "Replacing '$FULL_SERVICE_NAME' without stopping it first..."
    docker service update --force --detach=false "$FULL_SERVICE_NAME" || true
    # The command also exits 0 after a rollback, so ask swarm whether the new task really took over.
    UPDATE_STATE=$(docker service inspect "$FULL_SERVICE_NAME" --format '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}')
    if [ "$UPDATE_STATE" != "completed" ]; then
      echo "The new '$FULL_SERVICE_NAME' never got healthy ($UPDATE_STATE). The old one is still serving." >&2
      exit 1
    fi
    echo "Service restarted."
  else
    # Get current replica count before stopping
    CURRENT_REPLICAS=$(docker service ls --filter "name=${FULL_SERVICE_NAME}" --format "{{.Replicas}}" | cut -d'/' -f2)

    if [ -z "$CURRENT_REPLICAS" ] || [ "$CURRENT_REPLICAS" -lt 1 ]; then
      CURRENT_REPLICAS=1
    fi

    echo "Restarting service '$FULL_SERVICE_NAME'..."
    echo "Stopping service..."
    docker service scale "${FULL_SERVICE_NAME}=0"

    echo "Waiting for service to stop..."
    sleep 2

    echo "Starting service with $CURRENT_REPLICAS replica(s)..."
    docker service scale "${FULL_SERVICE_NAME}=${CURRENT_REPLICAS}"
    echo "Service restarted."
  fi

elif [ "$COMMAND" == "scale" ]; then
  if [ -z "$3" ]; then
    echo "Usage: $PROG <service_name> scale <replicas>"
    echo "Example: $PROG server scale 0  # Stop service"
    echo "         $PROG server scale 3  # Scale to 3 replicas"
    exit 1
  fi

  REPLICA_COUNT="$3"

  # Validate replica count is a number
  if ! [[ "$REPLICA_COUNT" =~ ^[0-9]+$ ]]; then
    echo "Error: Replica count must be a valid number"
    exit 1
  fi

  echo "Scaling service '$FULL_SERVICE_NAME' to $REPLICA_COUNT replica(s)..."
  docker service scale "${FULL_SERVICE_NAME}=${REPLICA_COUNT}"
  echo "Service scaled."

else
  echo "Invalid command: $COMMAND"
  echo
  usage
  exit 1
fi

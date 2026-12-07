#!/usr/bin/env bash
# Weekly prune. With FRESH_WORKSPACE=true the work trees are already wiped per
# job, so what accumulates is (a) tool caches, (b) each dind's image/layer
# store and (c) each dind's leftover containers and volumes. Everything is
# pruned AGE-BASED, so a running job's working set is never a candidate.
set -euo pipefail

TOOL_CACHE_DIRS="${TOOL_CACHE_DIRS:-}"
DIND_HOSTS="${DIND_HOSTS:-}"
MAX_AGE_DAYS="${MAX_AGE_DAYS:-14}"
LEFTOVER_MAX_AGE_HOURS="${LEFTOVER_MAX_AGE_HOURS:-24}"
INTERVAL_SECONDS="${INTERVAL_SECONDS:-604800}"
DRY_RUN="${DRY_RUN:-false}"
PRUNE_DOCKER="${PRUNE_DOCKER:-true}"

log() { echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] $*"; }

prune_tool_caches() {
  [[ -n "${TOOL_CACHE_DIRS}" ]] || return 0
  IFS=',' read -r -a dirs <<<"${TOOL_CACHE_DIRS}"
  for cache in "${dirs[@]}"; do
    [[ -d "${cache}" ]] || continue
    log "  ${cache} ($(du -sh "${cache}" 2>/dev/null | cut -f1))"
    # Whole tool/version dirs, never individual files: deleting part of a
    # toolchain leaves it half-installed and the next job fails obscurely.
    for version_dir in "${cache}"/*/*; do
      [[ -d "${version_dir}" ]] || continue
      if [[ -z "$(find "${version_dir}" -newermt "-${MAX_AGE_DAYS} days" -print -quit 2>/dev/null)" ]]; then
        if [[ "${DRY_RUN}" == "true" ]]; then
          log "    DRY_RUN would remove stale toolchain: ${version_dir}"
        else
          log "    removing stale toolchain: ${version_dir}"
          rm -rf -- "${version_dir}"
        fi
      fi
    done
  done
}

# Stopped containers and unreferenced volumes are job leftovers. The runner
# removes a job's service containers with `docker rm --force`, without -v, so
# every postgres/mysql/mssql service leaves its anonymous data volume behind.
# Nothing reuses them, so they get a short threshold instead of MAX_AGE_DAYS;
# the threshold only has to outlast the longest job (a step can `docker create`
# a container and `docker cp` out of it later, or create a volume before use).
#
# `docker volume prune` has no `until` filter, so volumes are aged by their
# CreatedAt by hand. A volume a container still references is never dangling,
# and `docker volume rm` refuses one that became referenced in the meantime.
prune_dangling_volumes() {
  local h="$1" cutoff v created removed=0 kept=0
  cutoff="$(date -u -d "-${LEFTOVER_MAX_AGE_HOURS} hours" +%s)"
  while IFS= read -r v; do
    [[ -n "${v}" ]] || continue
    created="$(DOCKER_HOST="${h}" docker volume inspect --format '{{.CreatedAt}}' "${v}" 2>/dev/null)" || continue
    created="$(date -u -d "${created}" +%s 2>/dev/null)" || continue
    if ((created >= cutoff)); then
      kept=$((kept + 1))
    elif [[ "${DRY_RUN}" == "true" ]] || DOCKER_HOST="${h}" docker volume rm "${v}" >/dev/null 2>&1; then
      removed=$((removed + 1))
    fi
  done < <(DOCKER_HOST="${h}" docker volume ls -q --filter dangling=true 2>/dev/null)
  if [[ "${DRY_RUN}" == "true" ]]; then
    echo "${removed} would be removed, ${kept} younger than ${LEFTOVER_MAX_AGE_HOURS}h kept"
  else
    echo "${removed} removed, ${kept} younger than ${LEFTOVER_MAX_AGE_HOURS}h kept"
  fi
}

prune_dind_images() {
  [[ "${PRUNE_DOCKER}" == "true" && -n "${DIND_HOSTS}" ]] || return 0
  local hours=$((MAX_AGE_DAYS * 24))
  IFS=',' read -r -a hosts <<<"${DIND_HOSTS}"
  for h in "${hosts[@]}"; do
    if ! DOCKER_HOST="${h}" docker info >/dev/null 2>&1; then
      log "  ${h}: unreachable, skipped"
      continue
    fi
    local before
    before="$(DOCKER_HOST="${h}" docker system df --format '{{.Size}}' 2>/dev/null | head -1)"
    if [[ "${DRY_RUN}" == "true" ]]; then
      log "  DRY_RUN would prune ${h} (containers older than ${LEFTOVER_MAX_AGE_HOURS}h, images+builder older than ${hours}h, currently ${before})"
      log "    volumes: $(prune_dangling_volumes "${h}")"
      continue
    fi
    log "  ${h} before: ${before}"
    # Containers first: removing them is what frees their volumes and images.
    log "    containers: $(DOCKER_HOST="${h}" docker container prune -f --filter "until=${LEFTOVER_MAX_AGE_HOURS}h" 2>&1 | tail -1)"
    log "    volumes: $(prune_dangling_volumes "${h}")"
    log "    images:  $(DOCKER_HOST="${h}" docker image prune -af --filter "until=${hours}h" 2>&1 | tail -1)"
    log "    builder: $(DOCKER_HOST="${h}" docker builder prune -af --filter "until=${hours}h" 2>&1 | tail -1)"
  done
}

prune_once() {
  log "=== prune start (max age ${MAX_AGE_DAYS}d, leftovers ${LEFTOVER_MAX_AGE_HOURS}h, dry_run=${DRY_RUN}) ==="
  log "tool caches:"
  prune_tool_caches
  log "dind image stores:"
  prune_dind_images
  log "=== prune done ==="
}

# Backgrounded sleep + wait, with a trap: a foreground `sleep` would make the
# shell defer SIGTERM until the whole interval elapsed, so `docker compose down`
# would block for the full stop_grace_period on every shutdown.
trap 'log "signal received, shutting down"; exit 0' INT TERM

prune_once
while true; do
  log "sleeping ${INTERVAL_SECONDS}s until next prune"
  sleep "${INTERVAL_SECONDS}" &
  wait $! || true
  prune_once
done

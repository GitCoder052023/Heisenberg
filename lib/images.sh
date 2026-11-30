# App images: labels that prove provenance, building, pruning.
# shellcheck shell=bash

hb_use state

# Every image carries the commit it was built from. A tag alone proves nothing:
# the question a deploy must answer is "were these bytes built from this
# commit", and only the image's own label can say so.
HB_LABEL_COMMIT="${HB_LABEL_PREFIX}.commit"

HB_LABEL_BUILT_BY="${HB_LABEL_PREFIX}.built-by"

HB_LABEL_CI_RUN="${HB_LABEL_PREFIX}.ci-run"

hb_image_exists() { "${HB_DOCKER_BIN}" image inspect "${HB_IMAGE_NAME}:$1" >/dev/null 2>&1; }

hb_image_label()  { "${HB_DOCKER_BIN}" image inspect --format "{{ index .Config.Labels \"$2\" }}" "${HB_IMAGE_NAME}:$1" 2>/dev/null || true; }

# True when image tag $1 was built from commit $2. This is what lets a deploy
# ship the exact artifact CI tested (built on this same Docker daemon by a
# self-hosted runner) instead of a second build of the same source.
hb_image_built_from() {
  [[ -n "$2" ]] || return 1
  hb_image_exists "$1" || return 1
  [[ "$(hb_image_label "$1" "${HB_LABEL_COMMIT}")" == "$2" ]]
}

hb_build_image() {   # tag sha log
  local tag="$1" sha="$2" log="$3"
  "${HB_DOCKER_BIN}" build --pull \
    --file "${HB_REPO}/${HB_DOCKERFILE}" \
    --label "${HB_LABEL_COMMIT}=${sha}" \
    --label "${HB_LABEL_BUILT_BY}=hb deploy on $(hostname -s 2>/dev/null || echo host)" \
    --tag "${HB_IMAGE_NAME}:${tag}" \
    "${HB_REPO}/${HB_BUILD_CONTEXT}" >"${log}" 2>&1
}

# Keeps the newest HB_IMAGE_KEEP images, and always the live, previous and
# last-good ones, so a rollback always has somewhere to land.
hb_prune_images() {
  local protected all tag n=0
  protected="$(printf '%s\n%s\n%s\n%s\n%s\n' "$(hb_current_tag)" "$(hb_previous_tag)" \
    "$(hb_last_good_tag)" "$(hb_color_tag blue)" "$(hb_color_tag green)" | grep -v '^$' || true)"
  all="$("${HB_DOCKER_BIN}" images --format '{{.Tag}}' "${HB_IMAGE_NAME}" 2>/dev/null | grep -v '^<none>$' || true)"
  [[ -n "${all}" ]] || return 0
  while IFS= read -r tag; do
    [[ -n "${tag}" ]] || continue
    n=$((n + 1))
    ((n <= HB_IMAGE_KEEP)) && continue
    grep -qx "${tag}" <<<"${protected}" && continue
    "${HB_DOCKER_BIN}" image rm "${HB_IMAGE_NAME}:${tag}" >/dev/null 2>&1 || true
    hb_info "pruned ${HB_IMAGE_NAME}:${tag}"
  done <<<"${all}"
}

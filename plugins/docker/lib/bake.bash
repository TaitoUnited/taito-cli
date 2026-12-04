#!/bin/bash

# Opt-in build mode (taito_docker_build_mode=bake). Builds the builder and
# runtime targets with one `docker buildx bake` call, uses a real BuildKit
# cache backend and pushes directly from BuildKit. The functions below use
# the variables of the calling docker::build (name, image_tag, save_image,
# dockertarget, build_context, service_dir, dockerfile and the image names).
# shellcheck disable=SC2154

function docker::is_bake_mode () {
  case ${taito_docker_build_mode:-two-step} in
    two-step) return 1 ;;
    bake) return 0 ;;
    *)
      echo "ERROR: Unknown taito_docker_build_mode '${taito_docker_build_mode}'. Use 'two-step' or 'bake'."
      exit 1
      ;;
  esac
}

# Validates the taito_docker_* settings and sets docker_cache, docker_output
# and docker_builder_output.
function docker::bake_config () {
  local container=true
  taito::is_current_target_of_type container || container=false

  docker_cache=${taito_docker_cache:-none}
  if [[ -z ${taito_docker_cache:-} ]] &&
     [[ ${taito_mode:-} == "ci" ]] &&
     [[ ${taito_ci_pull_docker_cache:-} != "false" ]] &&
     [[ ${taito_container_registry_provider:-} != "local" ]]; then
    docker_cache=registry
  fi
  case ${docker_cache} in
    registry|builder|none) ;;
    gha)
      if [[ -z ${ACTIONS_RUNTIME_TOKEN:-} ]]; then
        echo "ERROR: taito_docker_cache=gha needs ACTIONS_RUNTIME_TOKEN and ACTIONS_CACHE_URL (or ACTIONS_RESULTS_URL). Pass them to the Taito CLI container with 'docker run -e ACTIONS_RUNTIME_TOKEN -e ACTIONS_CACHE_URL -e ACTIONS_RESULTS_URL'."
        exit 1
      fi
      ;;
    *)
      echo "ERROR: Unknown taito_docker_cache '${docker_cache}'. Use 'registry', 'gha', 'builder' or 'none' with taito_docker_build_mode=bake."
      exit 1
      ;;
  esac

  # Load the runtime image only if something needs it locally
  docker_output=${taito_docker_output:-push}
  if [[ -z ${taito_docker_output:-} ]] && {
       [[ ${taito_container_registry_provider:-} == "local" ]] ||
       [[ ${container} == false ]] ||
       [[ ${save_image:-} == "true" ]] ||
       [[ ${taito_mode:-} != "ci" ]] ||
       [[ ${taito_ci_no_env:-} == "true" ]]
     }; then
    docker_output=load
  fi
  case ${docker_output} in
    push|load) ;;
    *)
      echo "ERROR: Unknown taito_docker_output '${docker_output}'. Use 'push' or 'load'."
      exit 1
      ;;
  esac

  # Load the builder image only for tests, packaging and image files
  if [[ ${taito_docker_push_builder:-} == "true" ]] &&
     [[ ${taito_container_registry_provider:-} == "local" ]]; then
    echo "ERROR: taito_docker_push_builder is not supported with the local container registry provider."
    exit 1
  fi

  docker_builder_output=none
  if [[ ${ci_exec_test:-} != "false" ]] ||
     [[ ${taito_mode:-} != "ci" ]] ||
     [[ ${container} == false ]] ||
     [[ ${save_image:-} == "true" ]]; then
    docker_builder_output=load
  elif [[ ${taito_docker_push_builder:-} == "true" ]]; then
    docker_builder_output=push
  fi

  echo "Docker build mode: bake, builder: ${taito_docker_builder:-default}," \
    "cache: ${docker_cache}, output: ${docker_output}," \
    "builder output: ${docker_builder_output}"
}

# Creates taito_docker_builder if it does not exist and a driver is given
function docker::ensure_builder () {
  local builder=${taito_docker_builder:-}
  local driver=${taito_docker_builder_driver:-}
  local endpoint=${taito_docker_builder_endpoint:-}

  if [[ ${builder} ]] && ! docker buildx inspect "${builder}" &> /dev/null; then
    case ${driver} in
      docker-container) ;;
      remote)
        if [[ -z ${endpoint} ]]; then
          echo "ERROR: taito_docker_builder_driver=remote needs taito_docker_builder_endpoint"
          exit 1
        fi
        ;;
      "")
        echo "ERROR: Docker builder '${builder}' does not exist. Create it, or set taito_docker_builder_driver to create it automatically."
        exit 1
        ;;
      *)
        echo "ERROR: Unknown taito_docker_builder_driver '${driver}'. Use 'docker-container' or 'remote'."
        exit 1
        ;;
    esac
    # A parallel artifact build may create the same builder at the same time
    (
      taito::executing_start
      docker buildx create --name "${builder}" --driver "${driver}" ${endpoint:+"${endpoint}"}
    ) || docker buildx inspect "${builder}" &> /dev/null || exit 1
    if [[ ${docker_cache} == "builder" ]] && [[ ${driver} == "docker-container" ]]; then
      echo "NOTE: Builder '${builder}' was just created, so taito_docker_cache=builder has no cache to use yet."
    fi
  fi

  docker buildx inspect ${builder:+"${builder}"} | grep -E '^(Name|Driver|BuildKit version):' || :
}

# Builds the given bake targets (runtime, builder) and records the images it
# pushed in ./taitoflag_images_pushed
function docker::bake_build () {
  local targets=("$@")
  local runtime_tags=("${image_untested}")
  local builder_tags=()

  if [[ ${docker_output} == "load" ]]; then
    runtime_tags+=("${image}")
  fi
  if [[ ${docker_builder_output} == "load" ]]; then
    builder_tags=("${image_builder_tagged}" "${image_builder_local}"
      "${image_builder_local_tagged}" "${image_tester}")
  elif [[ ${docker_builder_output} == "push" ]]; then
    builder_tags=("${image_builder_tagged}")
  fi

  local cache_branch=${taito_docker_cache_branch:-${taito_branch:-${taito_env:-local}}}
  local fallback_branch=${taito_docker_cache_fallback_branch:-}
  local bake_file
  bake_file=$(mktemp)
  jq -n \
    --arg context "$(cd "${build_context}" && pwd)" \
    --arg dockerfile "$(cd "${service_dir}" && pwd)/${dockerfile}" \
    --arg target "${dockertarget:-}" \
    --arg name "${name}" \
    --arg image_tag "${image_tag}" \
    --arg assets "${taito_static_assets_location:-}" \
    --arg builder_local "${taito_project}-${name}-builder" \
    --arg cache "${docker_cache}" \
    --arg cache_write "${taito_docker_cache_write:-true}" \
    --arg cache_prefix "${prefix}-cache:" \
    --arg cache_scope "${taito_project}-${name}" \
    --arg branch "${cache_branch//[^a-zA-Z0-9_.-]/-}" \
    --arg fallback "${fallback_branch//[^a-zA-Z0-9_.-]/-}" \
    --arg output "${docker_output}" \
    --arg builder_output "${docker_builder_output}" \
    --argjson runtime_tags "$(jq -cn '$ARGS.positional' --args "${runtime_tags[@]}")" \
    --argjson builder_tags "$(jq -cn '$ARGS.positional' --args "${builder_tags[@]}")" \
    '
    def cache_from(suffix):
      if $cache == "registry" then
        [$branch, $fallback | select(. != "") | "type=registry,ref=\($cache_prefix)\(.)\(suffix)"]
      elif $cache == "gha" then ["type=gha,scope=\($cache_scope)\(suffix)"]
      else [] end;
    def cache_to(suffix):
      if $cache_write != "true" then []
      elif $cache == "registry" then
        ["type=registry,ref=\($cache_prefix)\($branch)\(suffix),mode=max,image-manifest=true,oci-mediatypes=true"]
      elif $cache == "gha" then ["type=gha,scope=\($cache_scope)\(suffix),mode=max"]
      else [] end;
    def output(o):
      if o == "push" then ["type=registry"]
      elif o == "load" then ["type=docker"]
      else ["type=cacheonly"] end;
    {
      context: $context,
      dockerfile: $dockerfile,
      args: {
        BUILD_TARGET: $name,
        BUILD_VERSION: "UNKNOWN",
        BUILD_IMAGE_TAG: $image_tag,
        BUILD_STATIC_ASSETS_LOCATION: $assets
      }
    } as $common
    | {
      target: {
        builder: ($common + {
          target: "builder",
          tags: $builder_tags,
          "cache-from": cache_from("-builder"),
          "cache-to": cache_to("-builder"),
          output: output($builder_output)
        }),
        runtime: ($common + {
          tags: $runtime_tags,
          contexts: {
            "\($builder_local):\($image_tag)": "target:builder",
            "\($builder_local):latest": "target:builder"
          },
          "cache-from": cache_from(""),
          "cache-to": cache_to(""),
          output: output($output)
        } + (if $target != "" then {target: $target} else {} end))
      }
    }' > "${bake_file}"

  if [[ ${docker_builder_output} != "none" ]] && [[ " ${targets[*]} " != *" builder "* ]]; then
    targets+=(builder)
  fi

  local extra_args
  read -r -a extra_args <<< "${taito_docker_build_extra_args:-}"

  # Forget earlier pushes of the tags that this build replaces
  if [[ -f ./taitoflag_images_pushed ]]; then
    grep -vxF -e "${image_untested}" -e "${image_builder_tagged}" \
      ./taitoflag_images_pushed > ./taitoflag_images_pushed.tmp || :
    mv ./taitoflag_images_pushed.tmp ./taitoflag_images_pushed
  fi

  docker::ensure_builder
  (
    taito::executing_start
    docker buildx bake ${taito_docker_builder:+--builder "${taito_docker_builder}"} \
      -f "${bake_file}" "${extra_args[@]}" "${targets[@]}"
  )
  rm -f "${bake_file}"

  if [[ " ${targets[*]} " == *" runtime "* ]] && [[ ${docker_output} == "push" ]]; then
    echo "${image_untested}" >> ./taitoflag_images_pushed
  fi
  if [[ ${docker_builder_output} == "push" ]]; then
    echo "${image_builder_tagged}" >> ./taitoflag_images_pushed
  fi
}

# Pushes an image unless bake already pushed it
function docker::push_once () {
  if ! grep -qxF "$1" ./taitoflag_images_pushed 2> /dev/null; then
    docker::image_push "$1"
  fi
}

# Copies a pushed tag to a new tag in the registry, without moving layers
# through the local docker daemon
function docker::image_retag () {
  (
    taito::executing_start
    docker buildx imagetools create --tag "$2" "$1"
  )
}

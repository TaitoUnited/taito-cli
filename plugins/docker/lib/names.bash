#!/bin/bash

# Sets image name variables (prefix, image, image_untested, ...) for a target.
# Callers declare them local first.
# shellcheck disable=SC2034
function docker::set_image_names () {
  local name=${1:?Target name not given}
  local image_tag=${2:?Image tag not given}
  local image_path=${3}

  local path_suffix=""
  if [[ ${name} != "." ]]; then
    path_suffix="/${name}"
  fi

  if [[ ${image_path} == "" ]]; then
    image_path="${taito_container_registry:?}"
  fi

  prefix="${image_path}${path_suffix}"
  image="${prefix}:${image_tag}"
  image_untested="${image}-untested"
  image_latest="${prefix}:latest"
  image_builder="${prefix}-builder:latest"
  image_builder_tagged="${prefix}-builder:${image_tag}"

  image_builder_local="${taito_project:-}-${name}-builder:latest"
  image_builder_local_tagged="${taito_project:-}-${name}-builder:${image_tag}"
  image_tester="${taito_project:-}-${name}-tester:latest"
}

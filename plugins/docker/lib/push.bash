#!/bin/bash

function docker::image_pull () {
  if [[ ${taito_container_registry_provider:-} != "local" ]]; then
    (
      taito::executing_start
      docker pull "$1"
    )
  fi
  # TODO: docker pull for host registry provider?
}

function docker::image_push () {
  echo
  if [[ ${taito_container_registry_provider:-} != "local" ]]; then
    echo "Pushing image $1 to registry. This may take some time. Please be patient."
    if [[ ${1} == *":latest" ]]; then
      (
        taito::executing_start
        docker push "$1" || echo "WARNING: Pushing latest tag failed. Tag immutability enabled on image repository?"
      )
    else
      (
        taito::executing_start
        docker push "$1"
      )
    fi
  else
    taito::expose_ssh_opts
    echo "Pushing image $1 to registry. This may take some time. Please be patient."
    (
      taito::executing_start
      # TODO: remove hardcoded -untested prefix hack
      image_tag="$1"
      if [[ ${image_tag} == *"-untested" ]]; then
        echo 1 $image_tag
        docker save "${image_tag}" | \
          ssh ${ssh_opts} -C "${taito_host:?}" ${LINUX_SUDO} docker load
      else
        echo 2 $image_tag
        ssh ${ssh_opts} "${taito_host}" "
          ${LINUX_SUDO} bash -c '
            set -e
            ${taito_setv:-}
            docker tag ${image_tag}-untested ${image_tag}
          '
        "
      fi
    )
  fi
}

function docker::push () {
  : "${taito_project_path:?}"
  : "${taito_container_registry:?}"

  local name=${taito_target:?Target not given}
  local image_tag=${1:?Image tag not given}
  if [[ ${taito_docker_new_params:-} == "true" ]]; then
    local save_image=${3}
    local build_context=${4}
    local service_dir=${5}
    local dockerfile=${6}
    local image_path=${7}
  else
    local image_path=${2}
  fi

  # For non-containers we push only the builder image
  local push_only_builder=false
  if taito::is_current_target_of_type container; then
    echo "Target is a container. Pushing all images."
  else
    echo "Target is not a container. Pushing only the builder image."
    push_only_builder=true
  fi

  local version=$(cat "${taito_project_path}/taitoflag_version" 2> /dev/null)

  # shellcheck disable=SC2034 # Not every name is used here
  local prefix image image_untested image_latest image_builder \
    image_builder_tagged image_builder_local image_builder_local_tagged \
    image_tester
  docker::set_image_names "${name}" "${image_tag}" "${image_path}"

  if [[ ${taito_targets:-} != *"${name}"* ]]; then
    echo "ERROR: ${name} not included in taito_targets"
    exit 1
  else
    if [[ ! -f ./taitoflag_images_exist ]] && \
       ([[ ${taito_mode:-} != "ci" ]] || [[ ${ci_exec_build:-} == "true" ]])
    then
      echo "- Pushing images"
      if docker::is_bake_mode; then
        if [[ ${push_only_builder} == false ]]; then
          docker::push_once "${image_untested}"
        fi
        if [[ ${taito_docker_push_builder:-} == "true" ]]; then
          docker::push_once "${image_builder_tagged}"
        fi
      elif [[ ${push_only_builder} == false ]]; then
        docker::image_push "${image_untested}"
      fi
      if [[ ${taito_container_registry_provider:-} != "local" ]] &&
         ! docker::is_bake_mode; then
        if [[ $taito_ci_pull_docker_cache != "false" ]]; then
          docker::image_push "${image_builder}"
          docker::image_push "${image_latest}"
        fi
      fi
    else
      echo "- Image ${image_tag} already exists. Skipping push."
    fi
    if [[ ${version} ]] && [[ ${push_only_builder} == false ]]; then
      echo "- Tagging an existing image with semantic version ${version}"
      if docker::is_bake_mode &&
         [[ ${taito_container_registry_provider:-} != "local" ]]; then
        # Without a new build, only the released image is guaranteed to exist
        local version_source=${image}
        if [[ ! -f ./taitoflag_images_exist ]] &&
           { [[ ${taito_mode:-} != "ci" ]] || [[ ${ci_exec_build:-} == "true" ]]; }; then
          version_source=${image_untested}
        fi
        docker::image_retag "${version_source}" "${prefix}:${version}"
      else
        (taito::executing_start; docker image tag "${image}" "${prefix}:${version}")
        docker::image_push "${prefix}:${version}"
      fi
    fi
  fi
}

function docker::package () {
  : "${taito_project_path:?}"
  : "${taito_container_registry:?}"

  local name=${taito_target:?Target not given}
  local image_tag=${1:?Image tag not given}
  if [[ ${taito_docker_new_params:-} == "true" ]]; then
    local save_image=${3}
    local build_context=${4}
    local service_dir=${5}
    local dockerfile=${6}
    local image_path=${7}
  else
    local image_path=${2}
  fi

  # shellcheck disable=SC2034 # Not every name is used here
  local prefix image image_untested image_latest image_builder \
    image_builder_tagged image_builder_local image_builder_local_tagged \
    image_tester
  docker::set_image_names "${name}" "${image_tag}" "${image_path}"

  # TODO: how to avoid hard coded base href? Perhaps does not matter, since you
  # can hard code base href in container implementation if it becomes a problem.
  local basePath="/${taito_target}"
  if [[ ${taito_target} == "client" ]]; then
    basePath=""
  fi
  local assetsPath="${basePath}"
  if [[ ${taito_cdn_project_path:-} ]] &&
     [[ ${taito_cdn_project_path} != "-"* ]]; then
    assetsPath="${taito_cdn_project_path}/${image_tag}/${taito_target}"
  fi
  local assetsDomain="${taito_cdn_domain:-}"

  if [[ ${taito_targets:-} != *"${name}"* ]]; then
    echo "ERROR: ${name} not included in taito_targets"
    exit 1
  elif [[ ${taito_mode:-} != "ci" ]] || [[ ${ci_exec_build:-} == "true" ]]; then
    # Copy and package files
    (
      echo "Packaging ./tmp/${taito_target}.zip for deployment"

      if [[ ${taito_verbose:?} == "true" ]]; then
        echo "Docker image /service contents"
        docker run \
          --user 0:0 \
          --entrypoint /bin/sh \
          "${image_untested}" \
          -c "ls -laF /service"
      fi

      taito::executing_start
      mkdir -p "./tmp/${taito_target}/service"
      default_docker_host_path="${taito_host_project_path:-$PWD}"
      docker run \
        --user 0:0 \
        -v "${DOCKER_HOST_PATH:-$default_docker_host_path}/tmp/${taito_target}:/tmp/${taito_target}" \
        --entrypoint /bin/sh \
        "${image_untested}" \
        -c "cp -r /service /tmp/${taito_target}"
      cd "./tmp/${taito_target}/service"

      echo > "${taito_vout}"
      echo "Directory contents" > "${taito_vout}"
      ls -laF > "${taito_vout}"

      if [[ "$(ls -A)" ]]; then
        # Replace BASE_PATH, ASSETS_DOMAIN, and ASSETS_PATH in source files
        find . -name '*.html' -exec sed -i -e \
          "s/BASE_PATH/${basePath//\//\\/}/g" {} \;
        find . -name '*.html' -exec sed -i -e \
          "s/ASSETS_DOMAIN/${assetsDomain//\//\\/}/g" {} \;
        find . -name '*.html' -exec sed -i -e \
          "s/ASSETS_PATH/${assetsPath//\//\\/}/g" {} \;
        find . -name 'runtime.*.js' -exec sed -i -e \
          "s/ASSETS_PATH/${assetsPath//\//\\/}/g" {} \;
        find . -name 'manifest.json' -exec sed -i -e \
          "s/ASSETS_PATH/${assetsPath//\//\\/}/g" {} \;
        find . -name 'manifest.json' -exec sed -i -e \
          "/start_url/d" {} \;

        # Double ASSETS_PATH quick fix
        find . -name '*.html' -exec sed -i -e \
          's|//assets|/assets|g' {} \;

        # Create zip package
        zipopts="-rq"
        if [[ ${taito_verbose:?} == "true" ]]; then
          zipopts="-r"
        fi
        echo > "${taito_vout}"
        echo "Creating ${taito_target}.zip" > "${taito_vout}"
        zip ${zipopts} "../../${taito_target}.zip" .
      fi
    )
  fi
}

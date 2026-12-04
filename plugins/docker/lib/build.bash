#!/bin/bash

function docker::build () {
  : "${taito_project:?}"
  : "${taito_container_registry:?}"
  : "${taito_target_env:?}"

  local name=${taito_target:?Target not given}
  local image_tag=${1:-dry-run}
  if [[ ${taito_docker_new_params:-} == "true" ]]; then
    local dockertarget=${2}
    local save_image=${3}
    local build_context=${4}
    local service_dir=${5}
    local dockerfile=${6}
    local image_path=${7}
  else
    local build_context=${2}
    local service_dir=${3}
    local dockerfile=${4}
    local image_path=${5}
  fi

  if [[ ${build_context} == "" ]]; then
    local build_context="./${name}"
  fi

  if [[ ${service_dir} == "" ]]; then
    local service_dir="./${name}"
  fi

  if [[ ${dockertarget} ]]; then
    local dockertarget_option="--target ${dockertarget}"
  fi

  if [[ -z "${dockerfile}" ]]; then
    if [[ -f "${service_dir}/Dockerfile.build" ]]; then
      dockerfile="Dockerfile.build"
    else
      dockerfile="Dockerfile"
    fi
  fi

  if ! taito::is_current_target_of_type container && \
     [[ ! -f "${service_dir}/${dockerfile}" ]]; then
    echo "Skipping build. Target is not a container and dockerfile doesn't exists."
    return
  fi

  if ! taito::is_current_target_of_type container && \
     [[ ${ci_exec_build:-} == "false" ]]; then
    echo "Skipping build. Target is not a container and should already be built."
    echo "TODO: We should check that the package exists in storage bucket!"
    return
  fi

  # shellcheck disable=SC2034 # Not every name is used here
  local prefix image image_untested image_latest image_builder \
    image_builder_tagged image_builder_local image_builder_local_tagged \
    image_tester
  docker::set_image_names "${name}" "${image_tag}" "${image_path}"

  # shellcheck disable=SC2034 # Used by docker::bake_build
  local docker_cache docker_output docker_builder_output
  if docker::is_bake_mode; then
    docker::bake_config
  fi

  # Check if images already exist
  if [[ ! -f ./taitoflag_images_exist ]] && docker manifest inspect "${image}" &> /dev/null; then
    echo "Image ${image} already exists on registry"
    echo "exist" > ./taitoflag_images_exist
  fi

  # REFACTOR: clean up this mess !!
  if [[ ${taito_targets:-} != *"${name}"* ]]; then
    echo "ERROR: ${name} not included in taito_targets"
    exit 1
  else
    if [[ -f ./taitoflag_images_exist ]] || \
       ([[ ${taito_mode:-} == "ci" ]] && [[ ${ci_exec_build:-} == "false" ]])
    then
      # Image should exist.
      # We pull the builder image for assets/function
      # publish and integration tests
      local count=0
      local pulled="false"

      # Skip pulling if there is no need to pull the image and
      # if `docker manifest inspect` works ok with this container registry
      if [[ ${taito_mode:-} == "ci" ]] && \
         [[ ${taito_ci_pull_always:-} != "true" ]] && \
         [[ ${ci_exec_build:-} == "false" ]] && \
         [[ ${ci_exec_test:-} == "false" ]] && \
         docker manifest inspect "${image}" &> /dev/null; then
        pulled="true"
        echo "exist" > ./taitoflag_images_exist
      fi

      while [[ $pulled == "false" ]]
      do
        count=$((count + 1))
        echo "- Pulling the existing image ${image_tag}."
        (
          set +e
          taito::executing_start;
          if docker::is_bake_mode; then
            docker::image_pull "${image}"
            exit
          fi
          docker::image_pull "${image}" && \
          docker::image_pull "${image_builder}" && \
          docker image tag "${image_builder}" "${image_builder_local}"
          docker image tag "${image_builder}" "${image_tester}"
          # TODO: we should pull/push the tagged image instead
          docker image tag "${image_builder}" "${image_builder_tagged}"
          docker image tag "${image_builder}" "${image_builder_local_tagged}"
        ) && pulled="true"
        if [[ $pulled == "true" ]]; then
          break
        elif [[ $count -gt 80 ]]; then
          echo "- ERROR: Image ${image_tag} not found from registry even after multiple retries. Not building a new image because ci_exec_build is set to '${ci_exec_build}' for '${taito_target_env}' environment."
          exit 1
        else
          echo "- WARNING: Image ${image_tag} not found from registry. Not building a new image because ci_exec_build is set to '${ci_exec_build}' for '${taito_target_env}' environment. Retry in 30 secs."
          sleep 30
        fi
      done

      # In bake mode, get the builder image only if tests or packaging need it
      if docker::is_bake_mode && [[ ${docker_builder_output} == "load" ]]; then
        if [[ ${taito_docker_push_builder:-} == "true" ]]; then
          docker::image_pull "${image_builder_tagged}"
          (
            taito::executing_start
            docker image tag "${image_builder_tagged}" "${image_builder_local}"
            docker image tag "${image_builder_tagged}" "${image_builder_local_tagged}"
            docker image tag "${image_builder_tagged}" "${image_tester}"
          )
        else
          docker::map_shared_dir "${service_dir}"
          docker::bake_build builder
        fi
      fi
    else
      # Image does not exist. Build it.
      echo "- Building image"

      docker::map_shared_dir "${service_dir}"

      if docker::is_bake_mode; then
        docker::bake_build runtime
      else (
        # Pull latest builder and production image to be used as cache
        cache_from_builder=""
        cache_from_latest=""
        if [[ $taito_ci_pull_docker_cache != "false" ]]; then
          docker::image_pull "${image_builder}" || :
          docker::image_pull "${image_latest}" || :
          cache_from_builder="--cache-from ${image_builder}"
          cache_from_latest="--cache-from ${image_latest}"
        fi

        # Build the build stage container separately so that it can be used as:
        # 1) Build cache for later builds using --cache-from
        # 2) Integration and e2e test executioner
        taito::executing_start
        docker buildx build \
          --load \
          --build-arg BUILDKIT_INLINE_CACHE=1 \
          --target builder \
          -f "${service_dir}/${dockerfile}" \
          --build-arg BUILD_TARGET="${name}" \
          --build-arg BUILD_VERSION="UNKNOWN" \
          --build-arg BUILD_IMAGE_TAG="${image_tag}" \
          --build-arg BUILD_STATIC_ASSETS_LOCATION="${taito_static_assets_location:-}" \
          ${cache_from_builder} \
          --tag "${image_builder}" \
          --tag "${image_builder_tagged}" \
          --tag "${image_builder_local}" \
          --tag "${image_builder_local_tagged}" \
          --tag "${image_tester}" \
          "${build_context}"
        # Build the production runtime
        # TODO use also latest production container as cache?
        docker buildx build \
          --load \
          --build-arg BUILDKIT_INLINE_CACHE=1 \
          ${dockertarget_option} \
          -f "${service_dir}/${dockerfile}" \
          ${cache_from_builder} \
          ${cache_from_latest} \
          --build-arg BUILD_TARGET="${name}" \
          --build-arg BUILD_VERSION="UNKNOWN" \
          --build-arg BUILD_IMAGE_TAG="${image_tag}" \
          --build-arg BUILD_STATIC_ASSETS_LOCATION="${taito_static_assets_location:-}" \
          --tag "${image}" \
          --tag "${image_untested}" \
          --tag "${image_latest}" \
          "${build_context}"
      )
      fi
    fi
    if [[ ${save_image} == "true" ]]; then
      (
        taito::executing_start
        # TODO: rename tester -> builder everywhere (also bitbucket cicd scripts)
        docker save --output "${name}-tester.docker" "${image_tester}"
        docker save --output "${name}.docker" "${image}"
        pwd
        ls *.docker
      )
    fi
  fi
}

# Copies ./shared into the service directory, replacing a shared symlink
function docker::map_shared_dir () {
  local service_dir=$1
  local shared_dest
  if [[ -d "./shared" ]]; then
    shared_dest="${service_dir}/shared"
    if [[ -L "${service_dir}/src/shared" ]]; then
      shared_dest="${service_dir}/src/shared"
    fi
    if [[ -L "${shared_dest}" ]]; then
      rm -rf "${shared_dest}"
    fi
    if [[ ! -f "${shared_dest}" ]] && [[ ! -d "${shared_dest}" ]]; then
      echo "Mapping ./shared to ${shared_dest}"
      cp -r ./shared "${shared_dest}"
    fi
  fi
}

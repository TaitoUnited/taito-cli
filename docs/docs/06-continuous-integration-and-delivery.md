## 6. Continuous integration and delivery

In most cases your CI/CD tool needs only to execute a bunch of simple Taito CLI commands to get the job done. Everything is already configured in taito-config.sh, and Taito CLI provides support for various infrastructures by plugins. This means that you can also easily run any of the CI/CD steps manually from command line using _Taito CLI_. A typical CI/CD process would consist of the following steps. Run `taito -h` to see decription of the commands.

```shell
# Prepare build
taito build prepare:$BRANCH

# Prepare all artifacts for deployment (execute in parallel)
taito artifact prepare:client:$BRANCH $COMMIT_SHA
taito artifact prepare:server:$BRANCH $COMMIT_SHA

# Deploy the changes to target environment
(taito env apply:$BRANCH)
taito db deploy:$BRANCH
taito deployment deploy:$BRANCH $COMMIT_SHA

# Test and verify deployment
taito deployment wait:$BRANCH
taito test:$BRANCH
taito deployment verify:$BRANCH

# Release all artifacts (execute in parallel)
taito artifact release:client:$BRANCH $COMMIT_SHA
taito artifact release:server:$BRANCH $COMMIT_SHA

# Release build
taito build release:$BRANCH

# ON FAIL: Revert deployment on fail
taito deployment revert:$BITBUCKET_BRANCH $COMMIT_SHA
taito db revert:$BITBUCKET_BRANCH $COMMIT_SHA
```

If you want your CI/CD to do more that it currently does, try not to add more CI/CD steps. Instead, enable plugins or add project specific custom commands that do additional operations within the current CI/CD steps. This way CI/CD scripts remain reusable and CI/CD pipeline consists of standard steps that can be easily run either automatically or manually. For example, if you want to do something extra at the end of the CI/CD script, just enable some plugin that executes the additional operation on `taito build release`, or add a custom command to your package.json (e.g. `"build-release": "echo 'Do something extra'"`).

### CI/CD optimized Docker images

Taito CLI [container repository](https://github.com/TaitoUnited/taito-cli/pkgs/container/taito-cli) provides the following stable Docker images optimized for CI/CD:

- `ci`: CI/CD image without any cloud provider specific tools.
- `ci-aws`: CI/CD image for **Amazon Web Services**.
- `ci-azure`: CI/CD image for **Microsoft Azure**.
- `ci-gcp`: CI/CD image for **Google Cloud Platform**.
- `ci-do`: CI/CD image for **Digital Ocean**.
- `ci-openshift`: CI/CD image for **OpenShift**.
- `ci-all`: CI/CD image that includes tools for all cloud providers.

If your CI/CD pulls the whole Docker image on each build, optimize the image pull by setting up caching on your CI/CD, or by using your own Docker registry as a mirror. You can also create a custom Docker image, that includes only the tools that you actually need.

### Docker layer caching

By default, `taito artifact prepare` builds images in two steps and caches layers through the `latest` images. On ephemeral CI runners this cache rarely helps. Set `taito_docker_build_mode=bake` to build with `docker buildx bake` and a real BuildKit cache instead. Bake mode pushes `<tag>-untested` directly from BuildKit, loads images only when tests or packaging need them, and never pulls or pushes `latest`. Existing Dockerfiles work unchanged. See the [Docker build settings](05-configuration.md#common-settings-in-project-specific-configuration-file).

**GitHub-hosted runners:** use a registry cache. Taito CLI runs in a container, so let it create its own builder:

```shell
taito_docker_build_mode=bake
taito_docker_cache=registry
taito_docker_builder=taito
taito_docker_builder_driver=docker-container
```

The cache is stored as `<image>-cache:<branch>` in the container registry, so the cache tags must be mutable. If your registry enforces immutable tags, use a separate repository for the cache. For the GitHub Actions cache, set `taito_docker_cache=gha` and pass `ACTIONS_RUNTIME_TOKEN`, `ACTIONS_CACHE_URL` and `ACTIONS_RESULTS_URL` to the Taito CLI container (`docker run -e ACTIONS_RUNTIME_TOKEN ...`).

**Blacksmith and other runners with a persistent builder:** use `taito_docker_cache=builder`. Layers stay in the builder's own storage, so nothing is imported or exported. With Blacksmith, set up the builder with `useblacksmith/setup-docker-builder` (one `cache-key` per project), mount its BuildKit socket into the Taito CLI container, and point Taito CLI to it:

```shell
taito_docker_build_mode=bake
taito_docker_cache=builder
taito_docker_builder=blacksmith
taito_docker_builder_driver=remote
taito_docker_builder_endpoint=unix:///path/to/buildkitd.sock
```

`docker buildx inspect` on the runner shows the socket path. This setup has been tested with a long-lived `buildkitd`, but not yet on Blacksmith itself. Note that Blacksmith saves the cache only if no step of the job failed.

Things to consider:

- **Cache trust:** if production promotes images from a branch whose builds read the same cache, keep untrusted builds such as pull requests from writing to it. With `registry` and `gha` caches, set `taito_docker_cache_write=false` for those builds. A persistent builder (`builder` cache) always updates its own cache, so use a separate builder for untrusted builds, or a provider setting such as Blacksmith's branch protection.
- **Freshness:** cached `apt-get` and `apk` layers never get security updates. Rebuild them periodically, for example with `taito_docker_build_extra_args="--set *.args.CACHE_BUST=2026-12"` and a matching `ARG CACHE_BUST` in the Dockerfile.
- **Cache mounts:** `RUN --mount=type=cache` contents persist only with the `builder` cache.
- **Dockerfiles:** install production dependencies from the lockfile in their own stage, so that the layers keep the same digest and are not uploaded again on every build.

### Deployment to multiple platforms

You can deploy the same application to multiple platforms. For example, your development and testing environments may reside on Google Cloud Platform to enable easy access for external personnel. Furthermore, your staging, canary, and production environments may reside on-premises to fulfill extra security requirements. You can define separate settings for each environment (local, dev, test, prod, ...) in your project specific `taito-config.sh` file. Furthermore, if you look at the template settings in your `~/.taito/taito-config.sh` file, you may notice that there is a separate production zone definition (`template_default_*_prod`). By modifying these settings, you may define that staging, canary and production environments of a newly created project is deployed to different zone than development and testing environments.

You may even deploy the same git branch simultaneously to multiple platforms.
The [full-stack-template](https://github.com/TaitoUnited/full-stack-template) supports `TAITO_CONFIG_OVERRIDE` environment variable for configuration overrides. Just define path to a configuration overrides file in your CI/CD script with the `TAITO_CONFIG_OVERRIDE` environment variable, and it will be included in the configuration settings just before `scripts/taito/config/provider.sh`. The file may be either local file (e.g. `./my-overrides.sh`) or remote (e.g. `https://mydomain.com/configs/my-overrides.sh`).

### CI/CD without Taito CLI

If you for some reason cannot use Taito CLI in your CI/CD pipeline, you can easily implement the CI/CD steps yourself. First run each step manually with the verbose option (`taito -v`) to see the commands that Taito CLI executes under the hood. Then implement your CI/CD script based on those commands. You can also use `taito-config.sh` environment variables in your CI/CD script:

```shell
export taito_target_env=${BRANCH/master/prod}
. taito-config.sh
```

Note that the CI/CD process may slightly differ depending on environment. On dev and feature environments the artifacts are usually tagged using `untested` suffix, and on prod environment some additional steps are taken during `taito build release` to generate release notes, etc.

---

**Next:** [7. Infrastructure management](07-infrastructure-management.md)

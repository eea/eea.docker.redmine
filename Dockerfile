# syntax=docker/dockerfile:1.7

ARG REDMINE_BASE=redmine:6.1.7@sha256:7f92743343ff61b293effb741f9c93cc894abd89be3a870108c8a4514a5568e2
ARG RUBY_REQUIRED_PREFIX=3.4.13

FROM ${REDMINE_BASE} AS base

LABEL maintainer="EEA: IDM2 A-Team <eea-edw-a-team-alerts@googlegroups.com>"

ENV REDMINE_PATH=/usr/src/redmine \
  REDMINE_LOCAL_PATH=/var/local/redmine \
  BUNDLE_PATH=/usr/local/bundle \
  BUNDLE_APP_CONFIG=/usr/local/bundle \
  BUNDLE_WITHOUT=development:test \
  PATH=/usr/local/bundle/bin:${PATH} \
  RUBY_YJIT_ENABLE=1 \
  FAST_BOOT=1 \
  STARTUP_ASSET_FIXES=0 \
  APPLY_A1_THEME_OVERRIDES_ON_BOOT=0 \
  ASSETS_PRECOMPILE=0 \
  RUNTIME_PLUGIN_SYNC=0 \
  RUNTIME_THEME_SYNC=0

# Fail build if upstream base drifts away from the patched Ruby 3.4.13 line.
ARG RUBY_REQUIRED_PREFIX
RUN ruby -e 'req = "'"${RUBY_REQUIRED_PREFIX}"'"; abort("Ruby #{req}x is required, got #{RUBY_VERSION}") unless RUBY_VERSION.start_with?(req)'

# Build hosts may have broken or absent IPv6 egress; force IPv4 for apt so
# image builds do not depend on the builder's IPv6 connectivity.
RUN echo 'Acquire::ForceIPv4 "true";' > /etc/apt/apt.conf.d/99-force-ipv4

# Optional: bake RedmineUP assets into the image.
ARG PLUGINS_URL=
ARG PLUGINS_USER=
ARG PLUGINS_PASSWORD=
ARG A1_THEME_URL=
ARG A1_THEME_USER=
ARG A1_THEME_PASSWORD=
ARG A1_THEME_SHA256=
ARG A1_THEME_ZIP=a1_theme-4_1_2.zip
ARG REQUIRE_PRO_PLUGINS=0
ARG REQUIRE_A1_THEME=0
ARG EMBED_PRO_ASSETS=0

# Build-time helpers and manifests.
COPY addons.cfg ${REDMINE_PATH}/addons.cfg
RUN awk -F: '$1 == "plugin" && $2 != "" && $4 != "" { print $2 ":" $4 }' "${REDMINE_PATH}/addons.cfg" > "${REDMINE_PATH}/plugins.cfg"
COPY config/lib/ ${REDMINE_PATH}/config/lib/
COPY config/build/install_pro_assets.sh /usr/local/bin/install_pro_assets.sh
COPY config/build/compose_gemfile_from_plugins.rb /usr/local/bin/compose_gemfile_from_plugins.rb
COPY config/build/install_core_plugins.sh /usr/local/bin/install_core_plugins.sh
COPY config/build/additionals_query_prepend.patch ${REDMINE_PATH}/config/build/additionals_query_prepend.patch
COPY config/build/install_engine_integrations.rb /usr/local/bin/install_engine_integrations.rb

FROM base AS build

# Build stage: OS build toolchain + open-source plugin checkout.
# Inputs: base Redmine image, build plugin installers/manifests, git refs.
# Outputs: build toolchain installed, OSS plugins checked out, optional paid assets embedded.
# Why: compile-time packages (build-essential, -dev headers) live here only,
# so the runtime image carries no compiler toolchain CVE surface.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
  --mount=type=cache,target=/var/lib/apt,sharing=locked \
  apt-get update -q \
  && apt-get upgrade -y -q \
  && apt-get install -y --no-install-recommends git curl unzip build-essential default-libmysqlclient-dev libyaml-dev \
  && apt-get clean \
  && rm -rf /var/lib/apt/lists/* \
  && chmod 0755 /usr/local/bin/install_core_plugins.sh \
  && /usr/local/bin/install_core_plugins.sh \
  && chmod 700 /usr/local/bin/install_pro_assets.sh \
  && if [ "${EMBED_PRO_ASSETS}" = "1" ]; then \
       /usr/local/bin/install_pro_assets.sh; \
     else \
       echo "Skipping build-time install of paid plugins/themes (EMBED_PRO_ASSETS=${EMBED_PRO_ASSETS}); runtime sync/PVC will provide them"; \
     fi

# Stage 2: compose Gemfile from base+plugins+documented overrides.
# Inputs: Redmine Gemfile, plugin Gemfiles, config/overrides policy.
# Outputs: final deduplicated Gemfile/Gemfile.lock source for bundle stage.
# Why: keep gem policy explicit and avoid ad-hoc Dockerfile gem mutations.
COPY config/overrides/ ${REDMINE_PATH}/config/overrides/
RUN chmod 700 /usr/local/bin/compose_gemfile_from_plugins.rb \
  && ruby /usr/local/bin/compose_gemfile_from_plugins.rb \
  && find ${REDMINE_PATH}/plugins -mindepth 2 -maxdepth 2 -name Gemfile -delete

RUN chown -R redmine:redmine ${REDMINE_PATH} ${REDMINE_LOCAL_PATH}


FROM build AS gems

# Keep this in its own stage so most app/config edits do not invalidate gem install cache.
# Inputs: composed Gemfile from build stage.
# Outputs: fully installed production bundle.
# Why: maximize cache hits and keep runtime boot fast.
RUN --mount=type=cache,target=/usr/local/bundle/cache \
  printf "production:\n  adapter: mysql2\n\ntest:\n  adapter: mysql2\n" > ${REDMINE_PATH}/config/database.yml \
  && \
  gem install bundler:"$(tail -1 ${REDMINE_PATH}/Gemfile.lock | xargs)" \
  && /usr/local/bin/bundle config set path '/usr/local/bundle' \
  && /usr/local/bin/bundle config set --local without 'development test' \
  && /usr/local/bin/bundle config set retry '5' \
  && /usr/local/bin/bundle config set timeout '30' \
  && /usr/local/bin/bundle install --jobs 4 --no-cache \
  && /usr/local/bin/bundle exec ruby -e "require 'mysql2'; puts \"mysql2=#{Mysql2::VERSION}\"" \
  && /usr/local/bin/bundle clean --force \
  && chmod -R go-w /usr/local/bundle


FROM base AS runtime

# Stage 3: runtime wiring + entrypoint.
# Inputs: bundled gems + runtime scripts/config + custom migrations.
# Outputs: runnable image with clear startup/migrate behavior.
# Why: separate runtime concerns from build-time dependency work.
#
# Runtime OS packages: only what the entrypoint, crons and addon sync need at
# boot (git+python3 for the repo-sync crons, curl+unzip for addon/asset sync,
# cron+rsyslog+systemctl for root-mode deployments, graphviz for diagram
# export). Upgraded as a set to pick up fixed CVEs; the build toolchain from
# the build stage is deliberately not present here.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
  --mount=type=cache,target=/var/lib/apt,sharing=locked \
  apt-get update -q \
  && apt-get upgrade -y -q \
  && apt-get install -y --no-install-recommends git python3 curl unzip cron rsyslog graphviz systemctl \
  && apt-get clean \
  && rm -rf /var/lib/apt/lists/*

COPY --from=gems /usr/local/bundle /usr/local/bundle
COPY --from=gems /usr/src/redmine/Gemfile /usr/src/redmine/Gemfile
COPY --from=gems /usr/src/redmine/Gemfile.lock /usr/src/redmine/Gemfile.lock

# OSS plugins and themes checked out / embedded in the build stage.
COPY --from=build ${REDMINE_PATH}/plugins ${REDMINE_PATH}/plugins
COPY --from=build ${REDMINE_PATH}/themes ${REDMINE_PATH}/themes
# Empty ownership placeholder created by install_core_plugins.sh (build
# stage); the runtime repo-sync crons write git mirrors into it via the
# /var/local/redmine volume.
COPY --from=build ${REDMINE_LOCAL_PATH} ${REDMINE_LOCAL_PATH}

# The build stage chowns the whole app tree redmine:redmine; the COPYs above
# re-rooted parts of it, so restore the same ownership for the runtime.
RUN chown -R redmine:redmine ${REDMINE_PATH} ${REDMINE_LOCAL_PATH}

# Install eea cron tools
COPY crons/ ${REDMINE_LOCAL_PATH}/crons
COPY config/runtime/install_plugins.sh ${REDMINE_PATH}/install_plugins.sh
COPY redmine_jobs /var/redmine_jobs.txt

RUN sed -i '/#cron./c\cron.*                          \/proc\/1\/fd\/1' /etc/rsyslog.conf \
  && sed -i '/cron./c\cron.*                          \/proc\/1\/fd\/1' /etc/rsyslog.conf \
  && sed -i 's/-\/var\/log\/syslog/\/proc\/1\/fd\/1/g' /etc/rsyslog.conf \
  && systemctl enable rsyslog

RUN echo "export REDMINE_PATH=$REDMINE_PATH\nexport BUNDLE_PATH=$BUNDLE_PATH\nexport BUNDLE_APP_CONFIG=$BUNDLE_PATH\nexport PATH=$BUNDLE_PATH/bin:$PATH" > ${REDMINE_PATH}/.profile \
  && chown redmine:redmine ${REDMINE_PATH}/.profile \
  && usermod -d ${REDMINE_PATH} redmine

# Send Redmine logs on STDOUT/STDERR
COPY config/additional_environment.rb ${REDMINE_PATH}/config/additional_environment.rb

# Add email configuration
COPY config/configuration.yml ${REDMINE_PATH}/config/configuration.yml
COPY config/cable.yml ${REDMINE_PATH}/config/cable.yml
COPY config/queue.yml ${REDMINE_PATH}/config/queue.yml
COPY config/mission_control_jobs.rb ${REDMINE_PATH}/config/initializers/mission_control_jobs.rb
COPY config/initializers/rack_mini_profiler.rb ${REDMINE_PATH}/config/initializers/rack_mini_profiler.rb
COPY config/initializers/test_runtime_compat.rb ${REDMINE_PATH}/config/initializers/test_runtime_compat.rb
COPY config/initializers/runtime_compat.rb ${REDMINE_PATH}/config/initializers/runtime_compat.rb
COPY config/recurring.yml ${REDMINE_PATH}/config/recurring.yml
COPY db/migrate/*.rb ${REDMINE_PATH}/db/migrate/
COPY config/runtime/apply_a1_theme_overrides.sh /usr/local/bin/apply_a1_theme_overrides.sh
COPY config/runtime/prepare_addons_assets.sh /usr/local/bin/prepare_addons_assets.sh
COPY config/runtime/sync_addons_bundle.sh /usr/local/bin/sync_addons_bundle.sh
COPY config/runtime/sync_addons_from_dir.sh /usr/local/bin/sync_addons_from_dir.sh
COPY config/runtime/sync_addons_from_share.sh /usr/local/bin/sync_addons_from_share.sh
COPY config/runtime/share_meta_probe.rb /usr/local/bin/share_meta_probe.rb
COPY config/runtime/migration_runner.rb ${REDMINE_PATH}/config/runtime/migration_runner.rb
COPY config/runtime/common.sh /usr/local/bin/common.sh
COPY config/runtime/kconv.rb ${REDMINE_PATH}/lib/kconv.rb
COPY scripts/seed_perf_data.rb ${REDMINE_PATH}/scripts/seed_perf_data.rb

# Add SolidQueue integration in a dedicated build step.
RUN set -euo pipefail \
  && cd ${REDMINE_PATH} \
  && chmod 0755 /usr/local/bin/install_engine_integrations.rb \
  && /usr/local/bin/bundle exec ruby /usr/local/bin/install_engine_integrations.rb

COPY theme_overrides/ ${REDMINE_PATH}/theme_overrides/
RUN set -euo pipefail \
  && chmod 0755 /usr/local/bin/apply_a1_theme_overrides.sh \
  && chmod 0755 /usr/local/bin/prepare_addons_assets.sh \
  && chmod 0755 /usr/local/bin/sync_addons_bundle.sh \
  && chmod 0755 /usr/local/bin/sync_addons_from_dir.sh \
  && chmod 0755 /usr/local/bin/sync_addons_from_share.sh \
  && chmod 0755 /usr/local/bin/share_meta_probe.rb \
  && chmod 0755 /usr/local/bin/common.sh \
  && chmod 0755 ${REDMINE_PATH}/config/runtime/migration_runner.rb \
  && chmod 0755 ${REDMINE_PATH}/config/lib/addons_manifest.rb \
  && /usr/local/bin/apply_a1_theme_overrides.sh \
  && ADDONS_CURRENT_DIR="${REDMINE_PATH}" \
     PLUGINS_DIR="${REDMINE_PATH}/plugins" \
     THEMES_DIR="${REDMINE_PATH}/themes" \
     /usr/local/bin/prepare_addons_assets.sh \
  && install -d ${REDMINE_PATH}/plugins/additionals/assets/images \
  && install -d ${REDMINE_PATH}/plugins/redmine_contacts_helpdesk/assets/images \
  && install -m 0644 ${REDMINE_PATH}/theme_overrides/a1/images/icons.svg ${REDMINE_PATH}/plugins/additionals/assets/images/icons.svg \
  && install -m 0644 ${REDMINE_PATH}/theme_overrides/a1/images/loading.gif ${REDMINE_PATH}/plugins/redmine_contacts_helpdesk/assets/images/loading.gif

COPY plugins/zzzz_eea_patches ${REDMINE_PATH}/plugins/zzzz_eea_patches

COPY plugins/zzzz_eea_patches/app/views/projects/_helpdesk_tickets.html.erb \
    ${REDMINE_PATH}/plugins/redmine_contacts_helpdesk/app/views/projects/_helpdesk_tickets.html.erb

# Banner v0.5.3 templates with main_app route fixes; preserve upstream features
COPY plugins/zzzz_eea_patches/app/views/banner/_body_bottom.html.erb \
    ${REDMINE_PATH}/plugins/redmine_banner/app/views/banner/_body_bottom.html.erb
COPY plugins/zzzz_eea_patches/app/views/banner/_project_body_bottom.html.erb \
    ${REDMINE_PATH}/plugins/redmine_banner/app/views/banner/_project_body_bottom.html.erb

COPY start_redmine.sh /start_redmine.sh
RUN chmod 0755 /start_redmine.sh

# Non-root runtime: server, jobs, migrate and plugins-init all run as
# redmine (uid/gid 999). Re-chown the runtime-written files that the COPYs
# above created root-owned, so the entrypoint needs no CAP_DAC_OVERRIDE.
# plugins/ and theme_overrides/ are re-owned in full: the addon-sync step
# (start_redmine.sh) rm -rf's image-local plugin dirs to replace them with
# symlinks into the mounted /addons, which fails without write ownership.
RUN set -euo pipefail \
  && touch /etc/environment \
  && chown redmine:redmine /etc/environment /etc/default/cron \
  && chmod 600 /etc/environment \
  && chown -R redmine:redmine ${REDMINE_PATH}/plugins ${REDMINE_PATH}/theme_overrides ${REDMINE_PATH}/config

# Read-only root filesystem: the chart mounts an emptyDir at
# /var/local/redmine; runtime writes go through symlinks into that volume so
# the container rootfs can be read-only. database.yml is created at boot (no
# file in the image), so its symlink dangles until the first entrypoint run.
RUN set -euo pipefail \
  && L=${REDMINE_LOCAL_PATH} \
  && mkdir -p "${L}/config-cache" "${L}/tmp" \
  && { [ -e ${REDMINE_PATH}/.profile ] && mv ${REDMINE_PATH}/.profile "${L}/profile" || : > "${L}/profile"; } \
  && mv /etc/environment "${L}/environment" \
  && mv /etc/default/cron "${L}/default-cron" \
  && mv ${REDMINE_PATH}/config/configuration.yml "${L}/configuration.yml" \
  && mv ${REDMINE_PATH}/config/recurring.yml "${L}/recurring.yml" \
  && cp "${L}/configuration.yml" ${REDMINE_PATH}/config/configuration.yml.sample \
  && cp "${L}/recurring.yml" ${REDMINE_PATH}/config/recurring.yml.sample \
  && { [ -e ${REDMINE_PATH}/db/schema.rb ] && mv ${REDMINE_PATH}/db/schema.rb "${L}/schema.rb" || : > "${L}/schema.rb"; } \
  && { [ -e ${REDMINE_PATH}/db/.schema_cache.yml ] && mv ${REDMINE_PATH}/db/.schema_cache.yml "${L}/schema-cache.yml" || : > "${L}/schema-cache.yml"; } \
  && { [ -e ${REDMINE_PATH}/log ] && mv ${REDMINE_PATH}/log "${L}/log" || mkdir -p "${L}/log"; } \
  && { [ -e ${REDMINE_PATH}/themes ] && mv ${REDMINE_PATH}/themes "${L}/themes" || mkdir -p "${L}/themes"; } \
  && ln -s "${L}/environment" /etc/environment \
  && ln -s "${L}/default-cron" /etc/default/cron \
  && ln -s "${L}/profile" ${REDMINE_PATH}/.profile \
  && ln -s "${L}/database.yml" ${REDMINE_PATH}/config/database.yml \
  && ln -s "${L}/configuration.yml" ${REDMINE_PATH}/config/configuration.yml \
  && ln -s "${L}/recurring.yml" ${REDMINE_PATH}/config/recurring.yml \
  && ln -s "${L}/schema.rb" ${REDMINE_PATH}/db/schema.rb \
  && ln -s "${L}/schema-cache.yml" ${REDMINE_PATH}/db/schema-cache.yml \
  && chmod 755 "${REDMINE_PATH}/db" \
  && ln -s "${L}/config-cache" ${REDMINE_PATH}/config/cache \
  && ln -s "${L}/log" ${REDMINE_PATH}/log \
  && ln -s "${L}/themes" ${REDMINE_PATH}/themes \
  && chown -R redmine:redmine "${L}" \
  && chmod 600 "${L}/environment" "${L}/profile" "${L}/configuration.yml" "${L}/recurring.yml"

# 755 so the redmine user can traverse into config/ (read-only rootfs: the
# entrypoint writes the boot-created files through the emptyDir symlink).
RUN chmod 755 ${REDMINE_PATH}/config

# TMPDIR must point at the writable /var/local/redmine volume: with
# readOnlyRootFilesystem, /tmp and /var/tmp sit on the read-only rootfs and
# Dir.tmpdir raises when mini_magick loads at bundle require time.
# BUNDLE_FROZEN pins runtime bundler to the baked Gemfile.lock (matches 1.2).
ENV TMPDIR=/var/local/redmine/tmp
ENV BUNDLE_FROZEN=true

# Image default stays root, matching 6.1.7-1.x: the chart enforces non-root on
# the web/jobs containers via runAsUser, while hook init containers (plugins-init)
# rely on the image default user to create /work on the emptyDir.
USER root

ENTRYPOINT ["/start_redmine.sh"]
CMD []


FROM runtime AS ci-runtime

# CI test stages (docker-compose exec, test gem installs) still run as root.
USER root

# Startup honors this empty value when writing local Bundler settings for CI.
ENV BUNDLE_WITHOUT=
ENV TMPDIR=/var/local/redmine/tmp
ENV BUNDLE_FROZEN=true

# CI-only additions (kept out of production runtime image).
# The test bundle compiles native gems, so the build toolchain comes back in
# this CI stage only.
RUN set -euo pipefail \
  && apt-get update -q \
  && apt-get install -y --no-install-recommends python3 build-essential default-libmysqlclient-dev libyaml-dev \
  && apt-get clean \
  && rm -rf /var/lib/apt/lists/* \
  && printf "production:\n  adapter: mysql2\n\ntest:\n  adapter: mysql2\n" > ${REDMINE_LOCAL_PATH}/database.yml \
  && for gem_name in ci_reporter_minitest minitest-reporters mocha; do \
       if ! grep -Eq "^[[:space:]]*gem ['\\\"]${gem_name}['\\\"]" /usr/src/redmine/Gemfile; then \
         echo "gem '${gem_name}'" >> /usr/src/redmine/Gemfile; \
       fi; \
     done \
  && gem install bundler:"$(tail -1 ${REDMINE_PATH}/Gemfile.lock | xargs)" \
  && /usr/local/bin/bundle config set path '/usr/local/bundle' \
  && /usr/local/bin/bundle config unset without || true \
  && /usr/local/bin/bundle config set without '' \
  && BUNDLE_FROZEN=false /usr/local/bin/bundle install --jobs 4 --no-cache \
  && rm -f ${REDMINE_LOCAL_PATH}/database.yml

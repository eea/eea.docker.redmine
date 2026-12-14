# CI runtime Bundler lockfile

`ci-runtime` starts from the production `runtime` stage, then adds three
test-only gems to its copied Gemfile. That changes the dependency set, so its
`bundle install` must update the copied Gemfile.lock. Run that one install with
`BUNDLE_FROZEN=false`; keep `BUNDLE_FROZEN=true` in the resulting image to
prevent later lockfile drift.

The production stage replaces `config/database.yml` with a symlink to
`/var/local/redmine/database.yml`, which is empty until startup. Redmine's
Gemfile checks the database configuration during Bundler resolution. The CI
build creates a temporary file with the same adapters as the `gems` stage and
removes it after Bundler finishes, leaving startup to create the real file.

# ci-scripts

Re-usable continuous integration (CI) scripts and tools.

Owned by `#eng-infra`.

## goci

goci is a go application tool intended for use in CI. It helps with building, publishing, and deploying applications. It is the next evolution of many of the scripts in this repository, and offers more automation, configurability and optimization.

See the [README](./cmd/goci/README.md) for more details

## Scripts

### Note!!!
Before adding any new scripts, or changing major functionality, you should strongly consider doing that work in the new [private Clever orbs repo](https://github.com/Clever/circleci-orbs/tree/master) instead. Orbs are more composable, more powerful and more maintainable.

### General-purpose

The following scripts don't rely on any Clever-specific tooling.

#### Docker

Logs into Docker registry, then builds and pushes docker image.
Docker image is tagged with 7 character git commit SHA.

```
$ ./circleci/docker-publish [DOCKER_USER] [DOCKER_PASS] [DOCKER_EMAIL] [ORG]
```

#### NPM Publish

Authenticates to NPM and publishes a package.

```
$ ./circleci/npm-publish [NPM_TOKEN] [PACKAGE_DIR]
```

It packs the package once and publishes that tarball to npmjs and, for `@clever` packages, to
Clever's Artifactory registry, so both serve the same bytes. It behaves like the orb's
`npm-publish` in Clever/circleci-orbs. The registry doesn't depend on npmjs.

- **npmjs**: when `NPM_TOKEN` is given, as before. A version npmjs already has is skipped. With no
  token (`npm-publish $NPM_TOKEN ./` with `$NPM_TOKEN` empty), it publishes to Artifactory only.
- **Artifactory**: uses the job's CircleCI OIDC token. That needs the project in
  `artifactory/allowlists/publishers.yaml` in Clever/tf-core, and only works on its default
  branch. Without a Publisher credential, it warns and skips Artifactory. With one, a failed
  Artifactory publish fails the job.
- **npmjs fails**: it warns and still publishes to Artifactory. The job passes if the version
  landed in either. Re-running the job publishes Artifactory's copy to npmjs.
- **npmjs already has the version**: Artifactory gets npmjs's own tarball, not a rebuild, so
  lockfile integrity hashes still match. Re-running the job after the project is added to
  `publishers.yaml` copies it.

Tests: `test/npm-publish/npm-publish-test.sh` (needs node, npm, jq and curl; runs against a local
fake of both registries).

#### Github Release

Publishes content from `[ARTIFACTS_DIR]` as a Github Release.

```
$ ./circleci/github-release [--pre-release] <GITHUB_TOKEN> [ARTIFACTS_DIR]
```

### Clever internal

The following scripts depend on Clever-specific infrastructure and tooling.

#### Catapult

Publishes your application and build in [catapult](https://github.com/clever/catapult).

```
$ ./circleci/catapult-publish [CATAPULT_URL] [CATAPULT_USER] [CATAPULT_PASS] [APP_NAME]
```

If you need to publish multiple applications, run this command once for each.

#### Dapple

Deploys your application with [dapple](https://github.com/clever/dapple).
Requires that you've first pushed the Docker image and published the application to Catapult.

```
$ ./circleci/dapple-deploy <DAPPLE_URL> <DAPPLE_USER> <DAPPLE_PASS> <APP_NAME> [ENVIRONMENT] [DEPLOYMENT_STRATEGY]
```
**Note:** The default environment is `clever-dev` and the default deployment strategy is `confirm-then-deploy`.
Additionally you can choose a `no-confirm-deploy` strategy that does not require confirmation before deploying.


If you need to deploy multiple applications, run this command once for each.

#### Workflow

Publishes a workflow to [workflow-manager](https://github.com/clever/workflow-manager).

```
$ ./circleci/workflow-publish [WF_URL] [WF_USER] [WF_PASS] [WF_JSON]
```

## Platform Events Schema Management

### Updating deploy.created Schema

The `deploy.created` event schema is managed in the [EventBridge Schema Registry](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-schema-registry.html). Go code bindings are generated from the schema registry and committed to the repository.

The [schemabindings](https://github.com/Clever/slingshot/tree/master/cmd/schemabindings) CLI ([more on Guru](https://app.getguru.com/card/Taq46GGc/Platform-Events#kNyrF1btlJhv)) is declared as a Go tool dependency in [go.mod](./go.mod), and a `//go:generate` directive lives in [internal/platformevents/generate.go](./internal/platformevents/generate.go). To regenerate the bindings after the schema changes in the registry authenticate using the infra-admin AWS credentials then run:

```bash
make generate
```

The generated bindings are used in [internal/platformevents/deploy_publisher.go](./internal/platformevents/deploy_publisher.go) to publish deploy events.

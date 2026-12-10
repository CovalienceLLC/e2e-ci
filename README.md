# Covalience E2E tests — CI setup

Run the Covalience end-to-end test suite in your CI with one step. The runner
pulls a pre-built, pinned test image and executes it against your application; it
works on any Linux runner with `bash`, `curl`, `jq` and `docker`.

## What Covalience gives you

- A **license key** — one secret, issued once. Store it as a CI secret.
- The **auth URL**.

## Secrets to configure in your CI

| Name | What it is |
|---|---|
| `RR_LICENSE_KEY` | The license key Covalience issued you |
| `RR_AUTH_URL` | The auth URL Covalience gave you |
| `TEST_BASE_URL` | Your application under test |
| `RR_ROLE_CREDENTIALS` | Contents of `role_credentials.json` (the test accounts) |

`RR_ROLE_CREDENTIALS` holds your own test-account credentials and MFA seeds —
keep it in your secret store, never in the repo.

## Add the runner

You can either fetch the script from Covalience at run time (recommended — you
always get the current pinned version) or commit it to your repo.

### Recommended: fetch and verify at run time

Covalience publishes the script and its checksum per version. Your step fetches
it, verifies the checksum (so a tampered file never executes), and runs it:

```bash
set -euo pipefail
SCRIPT_URL="https://raw.githubusercontent.com/CovalienceLLC/e2e-ci/<commit-sha>/run-e2e.sh"
EXPECTED_SHA="<sha256-from-covalience>"
curl -fsSL "$SCRIPT_URL" -o /tmp/run-e2e.sh
echo "${EXPECTED_SHA}  /tmp/run-e2e.sh" | sha256sum -c -
bash /tmp/run-e2e.sh
```

The URL is pinned to an immutable commit, and the checksum guards against
tampering. In the platform snippets below, replace `ci/run-e2e.sh` with these
lines (keeping the same `env:` block).

### Alternative: commit the script

Commit [`run-e2e.sh`](./run-e2e.sh) to your repo (e.g. `ci/run-e2e.sh`) and call
it directly, as shown in the snippets below.

### GitHub Actions

```yaml
jobs:
  e2e:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: ci/run-e2e.sh
        env:
          RR_AUTH_URL:      ${{ secrets.RR_AUTH_URL }}
          RR_LICENSE_KEY:     ${{ secrets.RR_LICENSE_KEY }}
          TEST_BASE_URL:       ${{ secrets.TEST_BASE_URL }}
          RR_ROLE_CREDENTIALS: ${{ secrets.RR_ROLE_CREDENTIALS }}
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: e2e-results
          path: e2e-results/
```

### GitLab CI

```yaml
e2e:
  image: docker:27
  services: [docker:27-dind]
  before_script: [apk add --no-cache bash curl jq]
  script: [bash ci/run-e2e.sh]
  artifacts:
    when: always
    paths: [e2e-results/]
    reports:
      junit: e2e-results/junit.xml   # written by a suite run only: see Results
  # RR_* and TEST_BASE_URL set as masked CI/CD variables
```

### Bitbucket Pipelines

```yaml
pipelines:
  default:
    - step:
        services: [docker]
        script:
          - apt-get update && apt-get install -y jq
          - bash ci/run-e2e.sh
        artifacts: [e2e-results/**]
  # RR_* and TEST_BASE_URL set as repository variables (secured)
```

### Azure Pipelines

```yaml
pool: { vmImage: ubuntu-latest }
steps:
  - bash: ci/run-e2e.sh
    env:
      RR_AUTH_URL:       $(RR_AUTH_URL)
      RR_LICENSE_KEY:      $(RR_LICENSE_KEY)
      TEST_BASE_URL:        $(TEST_BASE_URL)
      RR_ROLE_CREDENTIALS: $(RR_ROLE_CREDENTIALS)
  - task: PublishTestResults@2
    condition: always()
    inputs:
      testResultsFormat: JUnit
      testResultsFiles: e2e-results/junit.xml   # written by a suite run only: see Results
```

## Options

Set these as environment variables to change behaviour:

| Variable | Default | Values |
|---|---|---|
| `RR_TEST_MODE` | `auto` | `auto`, `all-stories`, `story`, `smoke`, `regression`. See [Choosing what runs](#choosing-what-runs) |
| `TEST_RUN_MODE` | — | `smoke`, `regression`, or unset. Read in `auto` mode; forwarded into the test container when set |
| `RR_TEST_ARGS` | — | extra arguments for the test command, space-separated, e.g. `--workers=4`, or `--stories=107501,107506` to run only those stories (`auto` with no `TEST_RUN_MODE`, and `all-stories`) |
| `RR_IMAGE_TAG` | `stable` | any published tag |
| `RR_RESULTS_DIR` | `./e2e-results` | any path |
| `TEST_BROWSERS` | `chromium` | `chromium`, `firefox`, `webkit` (comma-separated) |
| `RR_ROLE_CREDENTIALS_FILE` | — | path to a file, instead of inline `RR_ROLE_CREDENTIALS` |
| `RR_PASS_ENV` | — | comma-separated names of environment variables to forward into the test container, e.g. `S3_UPLOAD_ENABLED,S3_BUCKET,AWS_REGION`. Only the names go on the command line; unset variables are skipped |
| `RR_REPORTERS` | `junit,list` (`config` in `auto` and `all-stories`) | Playwright reporters. `config` passes no `--reporter`, so the image's own config reporters (e.g. S3 upload) run |
| `RR_SAVE_REPORTS` | `false` (`true` in `auto` and `all-stories` when `RR_REPORTERS` is unset) | `true` saves the run's report folder (`report.json`, screenshots, videos) to `<RR_RESULTS_DIR>/suite-reports` |

## Choosing what runs

By default (`RR_TEST_MODE=auto`) the test image decides from `TEST_RUN_MODE`:

| `TEST_RUN_MODE` | Runs |
|---|---|
| unset (or empty) | every story, one at a time, in the order they were automated, each with its own settings |
| `smoke` | the tests tagged `@smoke`, across every story |
| `regression` | the tests tagged `@regression`, across every story |

Set `TEST_RUN_MODE` in the step's environment to pick a suite; leave it out to run
every story. An empty value counts as unset. Any other value stops the run with an
error.

The other `RR_TEST_MODE` values name the run outright and ignore `TEST_RUN_MODE`:
`all-stories`, `smoke`, `regression`, and `story` (a single story, chosen by
`TEST_STORY_ID`, which you then forward through `RR_PASS_ENV`).

Test images released before `auto` existed do not know it: with one of those, set
`RR_TEST_MODE` to `smoke`, `regression` or `all-stories`.

## Results

What the run writes depends on the run:

- **Every story** (`auto` with no `TEST_RUN_MODE`, or `all-stories`): each story is
  its own test run, so there is no single JUnit file. The HTML reports — one per
  story plus a combined one under `all-stories/` — are saved to
  `e2e-results/suite-reports/`. Publish that folder as an artifact.
- **A suite** (`smoke` or `regression`): with `RR_REPORTERS` at `junit,list`, the
  suite writes `e2e-results/junit.xml`. Point your CI's test-reporting step at it
  (shown above) to get pass/fail per test in the native UI. In `auto` mode set
  `RR_REPORTERS=junit,list` yourself, since `auto` defaults to `config`.

The step's exit code is non-zero when any test fails, in every mode.

## Notes

- **Docker must be available** on the runner. GitHub/Azure `ubuntu-latest` have
  it; GitLab needs the `docker:dind` service; Bitbucket needs the `docker`
  service (shown above).
- The pull credential the runner receives is **short-lived (\~1 hour)** and
  scoped to your repository only.
- Pin `RR_IMAGE_TAG` to a specific version instead of `stable` if you want to
  control exactly when you pick up a new release.

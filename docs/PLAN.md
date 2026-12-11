# Implementation plan

Work through the steps in order, one per Claude Code session/turn (`/next-step`).
Each step ends green: `make check` passes and the "Done when" commands work.
After each step, run the `code-reviewer` agent, then commit.

---

## Step 0 — Bootstrap the workspace
Config files already exist (`CLAUDE.md`s, `.claude/`, `pyproject.toml`, `Makefile`, pre-commit, CI).

- [x] Create the three uv workspace members with `src/` layout and an empty `tests/` package each:
  - `common/` → distribution `iris-common`, package `iris_common`; deps: `sqlalchemy>=2`, `psycopg[binary]>=3`
  - `seeder/` → `iris-seeder`, package `iris_seeder`; deps: `iris-common`, `pydantic>=2`, `pydantic-settings`, `kagglehub`; script `iris-seed = "iris_seeder.__main__:main"`
  - `api/` → `iris-api`, package `iris_api`; deps: `iris-common`, `flask>=3`, `pydantic>=2`, `pydantic-settings`, `gunicorn`
  - Workspace deps via `[tool.uv.sources] iris-common = { workspace = true }`
- [x] Each package has a `py.typed` file and a trivial test (`test_import.py`) so pytest/coverage run.
- [x] `uv sync --all-packages` creates `uv.lock`; `uv run pre-commit install`.
- [x] Add a short `README.md` (what it is, `make setup`, `make up`, URLs).

**Done when:** `make setup && make check` passes; `uv run pre-commit run --all-files` passes.

---

## Step 1 — Shared model (`common`)
- [x] `iris_common/models.py`: `Base(DeclarativeBase)`, `Species(StrEnum)` = setosa/versicolor/virginica,
      `Iris` table `iris`: `id` int PK (no autoincrement — comes from the CSV),
      four `Numeric(3, 1)` non-null columns, `species` `String(16)` non-null + index,
      `CheckConstraint` on species values.
- [x] `iris_common/db.py`: `make_engine(url: str) -> Engine`, `make_session_factory(engine) -> sessionmaker[Session]`.
- [x] Tests (SQLite): table creation, insert/select round-trip with `Decimal`, species check constraint rejects bad value.
- [x] Integration test fixture in `common/tests/conftest.py` (re-usable pattern): `pg_engine` that skips when
      `TEST_DATABASE_URL` is unset, creates tables, and drops them after the session.

**Done when:** `make check` passes.

---

## Step 2 — Seeder: parsing and source resolution
- [x] Download the dataset once on your machine and vendor it:
      `uv run --with kagglehub python -c "import kagglehub; print(kagglehub.dataset_download('uciml/iris'))"`
      then copy `Iris.csv` to `seeder/data/Iris.csv`. *(Manual step for the developer — Claude asks.)*
- [x] `config.py` (`Settings` via pydantic-settings), `parsing.py` (`IrisRow` model + `read_rows`),
      `source.py` (`resolve_dataset_path`) exactly as described in `seeder/CLAUDE.md`.
- [x] Test fixtures: `small.csv` (2 rows per species), `bad_number.csv`, `bad_species.csv`, `missing_column.csv`.
- [x] Tests: species mapping; each bad file raises an error that names the line; `DATASET_PATH` wins;
      kagglehub success path (monkeypatched to return a tmp dir); download failure with fallback on → vendored file;
      fallback off → error; the vendored file has 150 rows, 50 per species.

**Done when:** `make check` passes.

---

## Step 3 — Seeder: loading + database container
- [x] `loader.py`: `upsert_rows(engine, rows) -> int` with `sqlalchemy.dialects.postgresql.insert(...).on_conflict_do_update`,
      one transaction, `create_all` first; in the same transaction delete ids not in `rows` (empty `rows` keeps the table).
      `read_rows` rejects a duplicate `Id` with its line number.
- [x] `__main__.py`: `main() -> int` — logging setup, run, return 0/1; never raises to the top.
- [x] `docker-compose.yml` with `db` and `seeder`:
  - `db`: `postgres:17-alpine`, env from `.env`, named volume `pgdata`, healthcheck `pg_isready`,
    port `${DB_PORT}:5432`, mount `db/init/` to `/docker-entrypoint-initdb.d/`.
  - `db/init/01-test-db.sql`: `CREATE DATABASE iris_test;` (used by integration tests).
  - `seeder`: build `context: .`, `dockerfile: seeder/Dockerfile`; `depends_on: db: condition: service_healthy`;
    `restart: "no"`; named volume `kagglehub-cache` → `/home/app/.cache/kagglehub`.
  - `adminer`: `adminer:latest`, `depends_on: db: condition: service_healthy`,
    `ADMINER_DEFAULT_SERVER=db`, port `127.0.0.1:${ADMINER_PORT}:8080` (dev-only DB browser, localhost only;
    `ADMINER_PORT=8081` in `.env.example` because the frontend uses 8080). No healthcheck: nothing depends on it.
  - Add `adminer` to the services table in the root `CLAUDE.md` and its URL to `README.md`.
- [x] `seeder/Dockerfile`: `python:3.12-slim`, uv from `ghcr.io/astral-sh/uv`, `uv sync --frozen --no-dev --package iris-seeder`,
      copies `seeder/data/`, non-root user `app`, `CMD ["iris-seed"]`.
      Keep the workspace layout (`/app/seeder/src`, `/app/seeder/data`) and the editable install uv does by default:
      `source.VENDORED_CSV` is resolved relative to the package. Check with
      `docker compose run --rm seeder python -c "from iris_seeder.source import VENDORED_CSV; assert VENDORED_CSV.is_file()"`.
- [x] Tests: integration — upsert inserts 6 fixture rows; running twice keeps 6 rows; changed value is updated.
      Unit — `main()` returns 1 on parse error and on DB error (monkeypatched), 0 on success.

**Done when:** `make check` and `make test-integration` pass;
`docker compose up -d --wait db && docker compose run --rm seeder && docker compose run --rm seeder`
ends with `SELECT species, count(*) FROM iris GROUP BY 1` = 50/50/50.

---

## Step 4 — API skeleton
- [x] `create_app(settings=None, engine=None)`, `config.py`, `db.py` (scoped session per request, closed on teardown),
      `errors.py` (JSON envelope for 400/404/405/500 incl. Werkzeug `HTTPException`s), `GET /health`.
- [x] `api/tests/conftest.py`: `app` fixture on `sqlite+pysqlite:///:memory:` with `StaticPool`,
      tables created, sample rows (3 per species with distinct values); `client` fixture.
- [x] Tests: health 200; health 503 when the session raises; unknown route → 404 envelope; POST → 405 envelope;
      an unexpected exception → 500 envelope without stack trace.

**Done when:** `make check` passes.

---

## Step 5 — List and retrieve
- [x] `schemas.py`: `IrisOut` (floats in JSON), `ListResponse`.
- [x] `queries.py`: `build_list_query(species, filters)`; `routes.py`: `GET /iris/<species>` and `GET /iris/<species>/<int:id>`.
- [x] Tests: each species returns only its rows ordered by id; `count` is correct; unknown species → 404 `species_not_found`;
      retrieve OK; retrieve with an id of another species → 404 `not_found`; nonexistent id → 404.
- [x] Review fixes: species ownership in `queries.build_retrieve_query`; ids above int32 → 404 via
      `<int(max=...)>`; empty `ListQuery(extra="forbid")` + `ApiError` so unknown params → 400 `invalid_query`
      with `details` (pulled forward from Step 6).

**Done when:** `make check` passes.

---

## Step 6 — Filters
- [x] `ListQuery` Pydantic model with `extra="forbid"`: exact / `_min` / `_max` for the five columns
      (`id*` ints, others `Decimal` with max 1 decimal place); model validator for `_min > _max`.
- [x] Errors from the model validator have an empty `loc`: give them `field: "query"` in `details` and name both
      columns in the message (`id_min must be less than or equal to id_max`). Test: `?id_min=5&id_max=1` → that detail.
- [x] Translate validation errors to 400 `invalid_query` with `details`. *(Done in Step 5; Step 6 adds the fields.)*
- [x] Tests (parametrize!): exact match per column, min only, max only, min+max, combined columns,
      no match → empty list, unknown param, bad number, too many decimals, min > max.
- [x] Review fixes: decimals capped at `max_digits=3` (huge values were a 500 on PostgreSQL);
      empty values → 400 "Value must not be empty"; every `_min` > `_max` conflict reported, not just the first;
      `id*` filters limited to int32 (shared `MAX_ID`); repeated params → 400.

**Done when:** `make check` passes.

---

## Step 7 — Pagination
- [x] `page` / `per_page` in `ListQuery`; pagination only when at least one is present; `PageResponse`.
- [x] Count with `select(func.count()).select_from(subquery)` using the same filters.
- [x] Tests: no params → `ListResponse` shape; `page=1` → `per_page` 10 by default; `per_page=2` math for
      `total`/`pages`; last partial page; page past the end → empty items; `per_page=0`, `101`, `page=0` → 400;
      pagination + filters together.
- [x] An unknown query param → the 400 `invalid_query` error also carries `supported_params`
      (name → type and allowed values), generated from `ListQuery`'s JSON schema (decimal fields get a simple
      `{"type": "number", "format": "float", "decimal_places": 1}`). Document it in the contract in `api/CLAUDE.md`.
      Test: `?foo=1` returns `supported_params` with the filter and pagination params.
- [x] Review fixes: `build_list_query(species, query, order_by=None)` is unordered unless an order rule
      (`"<column>+"` / `"<column>-"`) is passed, so the count query skips sorting;
      the API passes `order_by=DEFAULT_ORDER_BY` (`"id+"`, a constant at the top of `routes.py`);
      an invalid rule raises `ValueError`. `extra` in the error envelope can't overwrite `code`/`message`/`details`.
      Tests for repeated `page`/`per_page` and for the largest page (`2147483647` → 200, empty `items`).
      On PostgreSQL the API engine uses `REPEATABLE READ`, so a page's `items` and `total` come from one snapshot
      (integration test checks `SHOW transaction_isolation`). `supported_params()` is cached.
- [x] Update `README.md` with what this step changes for users (services, URLs, endpoints, commands, env vars).

**Done when:** `make check` passes.

---

## Step 8 — API container
- [x] `api/Dockerfile` (same pattern as seeder), `CMD ["gunicorn", "-b", "0.0.0.0:5000", "-w", "2", "iris_api:create_app()"]`.
- [x] Compose `api`: `depends_on: seeder: condition: service_completed_successfully`,
      healthcheck with `python -c "urllib.request.urlopen('http://localhost:5000/health')"`, port `127.0.0.1:${API_PORT}:5000`
      (localhost only, like `db` and `adminer`; the frontend reaches it over the Compose network).
- [x] Update `README.md` with what this step changes for users (services, URLs, endpoints, commands, env vars).

**Done when:** `make up` then `curl localhost:5000/iris/setosa?page=1` returns 10 items and `total: 50`.

---

## Step 9 — Frontend scaffold
- [x] `npm create vue@latest frontend` with TypeScript, Router, Vitest, ESLint, Prettier (no Pinia, no JSX, no e2e).
      Keep the existing `frontend/CLAUDE.md`.
- [x] Ensure scripts `lint`, `format`, `format:check`, `type-check`, `test:unit` (with `--coverage`, `@vitest/coverage-v8`)
      exist; ESLint runs with `--max-warnings=0`; coverage thresholds 90 % in `vitest.config.ts`.
- [x] `vite.config.ts` dev proxy `/api` → `http://localhost:5000` with prefix rewrite.
- [x] Remove the scaffold's demo components/tests.
- [x] Update `README.md` with what this step changes for users (services, URLs, endpoints, commands, env vars).

**Done when:** `make check` (now including frontend) passes; `npm run build` passes.

---

## Step 10 — Local Kubernetes with kind + Kustomize
The backend stack (db, seeder, API) on a local kind cluster, started with one command. The frontend joins the cluster
in Step 15, together with its container. Compose stays as it is: the kind targets use a `k8s-` prefix because
`make up` / `make down` already run Compose.

- [x] `k8s/base/`: `namespace.yaml` (`iris`), `postgres/`, `seeder/`, `api/`, `ingress.yaml`, `kustomization.yaml`.
      Non-secret config (`LOG_LEVEL`, `DATASET_PATH=/app/seeder/data/Iris.csv`, so the cluster never downloads
      from Kaggle, `SEED_ALLOW_FALLBACK`) in a `configMapGenerator`.
- [x] PostgreSQL written by hand (no Helm chart): `StatefulSet` (`postgres:17-alpine`, 1 replica) with a
      `volumeClaimTemplates` PVC, headless `Service` `db` (so `DATABASE_URL` keeps host `db`), readiness probe `pg_isready`.
- [x] Seeder as a `Job` (`backoffLimit` 2, `ttlSecondsAfterFinished` so a re-deploy can recreate it) with an
      initContainer that loops on `pg_isready -h db` until Postgres accepts connections.
      It reuses the existing upsert, so running it twice keeps 150 rows.
- [x] API as `Deployment` + `Service` (`api:5000`), readiness and liveness probes on `/health`,
      `resources.requests`/`limits` on every container, non-root like the image.
- [x] `HorizontalPodAutoscaler` on the API (CPU target 70 %); it scales freely because the API is read-only and stateless.
      `make k8s-cluster` installs metrics-server (with `--kubelet-insecure-tls`, needed on kind).
- [x] Ingress (ingress-nginx): `/api` → `api` with the `/api` prefix stripped (same contract as nginx and Vite).
      The rewrite annotation applies to a whole Ingress, so the API route is its own Ingress object
      (Step 15 adds a second one for `/` → `frontend`).
- [x] `k8s/overlays/dev/` (1 replica everywhere, low requests/limits, HPA `maxReplicas: 1`) and
      `k8s/overlays/prod/` (API 3 replicas, HPA 3–6, higher limits). Images `iris-seeder` and `iris-api`
      set with the Kustomize `images:` field (tag `dev` for local builds).
- [x] Secrets: `secretGenerator` in each overlay reads `secrets.env` (gitignored) next to the `kustomization.yaml`;
      a committed `secrets.env.example` lists the keys (`POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB`,
      `DATABASE_URL`). Kustomize can't read files outside the overlay folder, so the root `.env` isn't reused.
      No secret in git: add `k8s/**/secrets.env` to `.gitignore`.
- [x] `k8s/kind-config.yaml`: one control-plane node labelled `ingress-ready=true`, `extraPortMappings` 80 and 443,
      so the Ingress answers on `http://localhost`.
- [x] Makefile: `k8s-cluster` (kind cluster + ingress-nginx + metrics-server, waits until ready, skipped if the cluster
      exists), `k8s-build` (seeder and API images, tag `dev`), `k8s-load` (`kind load docker-image`), `k8s-deploy`
      (deletes the old seeder Job, `kubectl apply -k k8s/overlays/dev`, waits with `kubectl wait`), `k8s-up` (runs all of
      the above in order, like `make up` for Compose), `k8s-down` (deletes the namespace, keeps the cluster),
      `k8s-destroy` (deletes the cluster). `k8s-smoke`: the API checks of `make smoke` against `http://localhost/api`.
- [x] Add the `k8s-*` targets to the Commands section of the root `CLAUDE.md`.
- [x] README: merge `## Requirements` and `## Getting started` into `## Install and Setup`, then add a "Kubernetes (kind)"
      part to it: prerequisites (Docker, kind, kubectl, make; inside WSL 2 on Windows), `make k8s-up` / `make k8s-down` /
      `make k8s-destroy`, URLs (`http://localhost/api/health`, `http://localhost/api/iris/setosa`), the alternative
      without Ingress (`kubectl -n iris port-forward svc/api 5000:5000`), and a note on giving WSL more memory with
      `%UserProfile%\.wslconfig` (`[wsl2]` `memory=8GB`, then `wsl --shutdown`).
- [x] README: Mermaid diagram of the cluster: Ingress → API → `db` StatefulSet + PVC, seeder Job → `db`,
      HPA → API Deployment, ConfigMap and Secret used by the pods.
- [x] Tests: `kubectl kustomize k8s/overlays/dev` and `k8s/overlays/prod` render without errors (run in CI from Step 11).

**Done when:** `make check` passes; from no cluster, `make k8s-up && make k8s-smoke` prints `smoke OK`;
`kubectl -n iris exec statefulset/db -- psql -U iris -c "SELECT count(*) FROM iris"` = 150 after running the seeder
Job twice; `kubectl -n iris get hpa api` shows a CPU value (not `<unknown>`); `make k8s-destroy` removes the cluster;
`git status` shows no `secrets.env`.

---

## Step 11 — CI with GitHub Actions + end-to-end test on kind
The existing `python` and `frontend` jobs in `.github/workflows/ci.yml` are the quality stage. This step adds a check of
the Kubernetes manifests and one job, `e2e-kind`, that builds the images once, tests them on a throwaway kind cluster
and, on `main` only, pushes those same images to GHCR. So GHCR only holds images that passed the end-to-end test.

- [x] Stage 1 (quality): the existing `python` (ruff, mypy, pytest with integration) and `frontend` jobs, plus a new
      `manifests` job: copy `secrets.env.example` to `secrets.env` in both overlays (the real files are gitignored, so
      a clean checkout doesn't have them), then `kubectl kustomize` dev and prod. `compose` stays as it is and
      doesn't block the push to GHCR.
- [x] Stage 2 `e2e-kind` (`needs: [python, frontend, manifests]`, `timeout-minutes: 30`), on pull requests and on `main`:
      install pinned versions of kind and kubectl, create the dev `secrets.env` from `secrets.env.example`, then run the
      same targets as locally: `make k8s-cluster k8s-build k8s-load k8s-deploy k8s-smoke`.
- [x] Last steps of `e2e-kind`, only for a push to `main` and only if the smoke test passed: log in to GHCR with
      `GITHUB_TOKEN`, `docker tag` the tested `iris-seeder:dev` and `iris-api:dev` images as
      `ghcr.io/portfolio-lucastg/iris-*:<commit SHA>` (GHCR needs the owner in lowercase) and `docker push` them. No rebuild.
- [x] Permissions: `contents: read` for the workflow, `packages: write` for `e2e-kind`, `persist-credentials: false` on its
      checkout. A job can't have different permissions per event, so pull requests from branches of this repository also
      get `packages: write`; accepted because the repository has a single maintainer.
- [x] On failure, print what is needed to debug: pods, events sorted by time, `describe pods`, logs of all containers and
      of the ingress-nginx controller.
- [x] Any failing step fails the workflow (no `continue-on-error`), and nothing is pushed after a failure.
- [x] `concurrency`: a new push to a pull request cancels its older run; runs on `main` are never cancelled.
- [x] `LABEL org.opencontainers.image.source` (repository URL) in `seeder/Dockerfile` and `api/Dockerfile`, so GHCR links the
      packages to this repository.
- [x] Update the comment about "Steps 11/12" in `k8s/overlays/prod/kustomization.yaml`: prod keeps the local `dev` tag.
- [x] Workflow status badge at the top of the README.
- [x] README `## Install and Setup`: how images are published (GHCR, from `main`, tag = commit SHA) and which checks to mark
      as required in the GitHub branch settings (`python`, `frontend`, `manifests`, `e2e-kind`, `compose`). This is a manual
      setting: without it a red pipeline doesn't block a merge.
- [x] README: Mermaid diagram of the pipeline: push → python + frontend + manifests → e2e on kind → push to GHCR
      (`main` only).
- [ ] Verified on GitHub: the "Done when" checks that need a push (green run on `main`, images in GHCR,
      forced failure on a pull request).

**Done when:** `make check` passes; a push to `main` runs all jobs green; the `ghcr.io/portfolio-lucastg/iris-*:<sha>`
images exist; a forced failure is caught: on a branch with a pull request, changing the readiness probe path in
`k8s/base/api/deployment.yaml` to `/wrong` makes `e2e-kind` fail and print the diagnostics, and nothing is pushed (try it,
then revert). Breaking `/health` in the code doesn't work for this: the unit tests fail first and `e2e-kind` is skipped.

---

## Step 12 — GitOps with Argo CD
- [ ] `make argocd`: installs Argo CD in the kind cluster (pinned version), waits until ready, applies
      `k8s/argocd/application.yaml`: an `Application` pointing at `k8s/overlays/dev` of this repository (`main`),
      namespace `iris`, `syncPolicy.automated` with `selfHeal: true` and `prune: true`, `CreateNamespace=true`.
- [ ] Make the `iris-seeder` and `iris-api` GHCR packages public (manual, once, in the GitHub package settings; the
      organization must allow public packages) so kind and Argo CD can pull them without credentials. Document it in the
      README, with the symptom when it is missing (`ImagePullBackOff`).
- [ ] The dev overlay uses the GHCR images (`ghcr.io/portfolio-lucastg/iris-*`).
- [ ] Makefile: `k8s-deploy` chooses the images at deploy time with `IMAGE_REGISTRY` (default empty) and `IMAGE_TAG`
      (default `dev`), without changing tracked files. The defaults keep using the local images, so `make k8s-up` and the
      `e2e-kind` job work as before.
- [ ] README `## Install and Setup`: run the cluster from the published images instead of building them:
      `make k8s-cluster`, then `make k8s-deploy IMAGE_REGISTRY=ghcr.io/portfolio-lucastg/ IMAGE_TAG=<sha>`.
- [ ] Sync waves (`argocd.argoproj.io/sync-wave`): Postgres 0 → seeder Job 1 → API 2 (the frontend joins wave 2 in Step 15).
      The seeder Job gets `argocd.argoproj.io/sync-options: Replace=true` because a Job can't be updated in place.
- [ ] Secret: Argo CD can't read the gitignored `secrets.env`, so the dev overlay stops generating the Secret and only
      references `iris-secrets`. `make argocd`, `make k8s-deploy` and the `e2e-kind` job create it from `secrets.env`
      (`kubectl create secret generic --from-env-file ... --dry-run=client -o yaml | kubectl apply -f -`).
      The prod overlay keeps its `secretGenerator`. No secret in git.
- [ ] CI change: after `e2e-kind` on `main`, a `deploy-tag` job runs `kustomize edit set image ...=<sha>` in `k8s/overlays/dev`,
      commits `[Plan] chore(deploy): use images <sha> [skip ci]` (no loop) and pushes with `contents: write`.
      CI never runs `kubectl` against a real cluster: Argo CD pulls the change (pull model). `e2e-kind` stays,
      it only deploys to a throwaway cluster.
      Required checks (Step 11) can also reject this direct push to `main`: check it first and, if needed, allow the
      bot to bypass them in the branch settings.
- [ ] README `## Install and Setup`: `make argocd`, open the UI with `kubectl -n argocd port-forward svc/argocd-server 8443:443`
      (https://localhost:8443), get the admin password with
      `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d`,
      register the Application (`kubectl apply -f k8s/argocd/application.yaml`).
- [ ] README section "Self-heal demo": `kubectl -n iris delete deployment api`, Argo CD recreates it within seconds;
      placeholder for a screenshot/GIF (`docs/images/argocd-self-heal.gif`).
- [ ] README note: in a real setup the application repo and the manifests repo are separate (CI tag commits don't
      pollute the app history or trigger app CI, manifest access is restricted separately, one manifests repo can
      serve several apps and environments); here they share one repo to keep the evaluation simple.
- [ ] README: Mermaid diagram of the GitOps flow: dev push → CI builds, tests on kind and pushes to GHCR →
      CI commits the new tag →
      Argo CD detects the change → syncs the cluster.

**Done when:** `make check` passes; on a fresh cluster, `make k8s-deploy` with `IMAGE_REGISTRY` and `IMAGE_TAG` set to a
published SHA, then `make k8s-smoke`, prints `smoke OK`; after `make k8s-cluster && make argocd`,
the Application is `Synced` and `Healthy`;
a push to `main` ends with a CI tag commit and Argo CD rolling out that SHA with no `kubectl apply` from anyone;
deleting the API Deployment by hand is undone by Argo CD.

---

## Step 13 — Frontend API client
- [ ] `src/api/types.ts` mirroring the contract; `src/api/iris.ts` with `listIris` / `getIris`; an `ApiError` class
      carrying `status`, `code`, `message`.
- [ ] Tests: query string building (omits empty filters, adds pagination only when enabled), successful parse,
      API error envelope → `ApiError`, network failure → `ApiError` with code `network_error`.
- [ ] Update `README.md` with what this step changes for users (services, URLs, endpoints, commands, env vars).

**Done when:** `make check` passes.

---

## Step 14 — Frontend screens
- [ ] Router, `SpeciesTabs`, `IrisTable`, `IrisFilters`, `PaginationControls`, `ErrorBanner`,
      `useIrisList` (URL query ⇄ state), `SpeciesListView`, `IrisDetailView`, `NotFoundView`.
- [ ] Tests: filters apply/clear update the route query; pagination toggle and next/prev; loading/empty/error states;
      unknown species route → not found; row click navigates to detail; detail shows 404 message.
- [ ] Update `README.md` with what this step changes for users (services, URLs, endpoints, commands, env vars).

**Done when:** `make check` passes; with `make up` running the API and `npm run dev`, the UI works manually.

---

## Step 15 — Frontend container + full stack (Compose and Kubernetes)
- [ ] `frontend/Dockerfile` (node:24-alpine build → nginx:alpine), `nginx.conf` with SPA fallback and `/api/` proxy.
- [ ] Compose `frontend`: `depends_on: api: condition: service_healthy`, port `${FRONTEND_PORT}:80`.
- [ ] Kubernetes: `k8s/base/frontend/` with `Deployment` + `Service` (`frontend:80`), readiness and liveness probes on `/`,
      requests/limits, non-root; dev 1 replica, prod 3 replicas; image `iris-frontend` in the overlays' `images:`.
      A second Ingress routes `/` → `frontend`. Argo CD sync wave 2.
- [ ] Makefile: `k8s-build` / `k8s-load` include `iris-frontend`; `k8s-smoke` also checks `http://localhost/` and
      `http://localhost/api/iris/virginica/150` (the same URLs as `make smoke`, without the port).
- [ ] CI: the `e2e-kind` job also builds, tests and pushes `iris-frontend` (make its GHCR package public, as in
      Step 12); the tag commit of Step 12 updates it too.
- [ ] README: add the frontend to the cluster diagram (Ingress → frontend) and its URLs (`http://localhost`,
      port-forward `kubectl -n iris port-forward svc/frontend 8080:80`).
- [ ] Update `README.md` with what this step changes for users (services, URLs, endpoints, commands, env vars).

**Done when:** `make up && make smoke` prints `smoke OK`; http://localhost:8080 works;
`make k8s-up && make k8s-smoke` prints `smoke OK` and http://localhost shows the UI; Argo CD syncs the frontend.

---

## Step 16 — Polish
- [ ] README: architecture diagram (Mermaid), endpoints with examples, dev workflow, how to run tests.
- [ ] CI green on GitHub (python, frontend, manifests, compose, e2e-kind, deploy-tag jobs).
- [ ] Run `code-reviewer` on the whole repo (`git diff` against the first commit) and fix findings.
- [ ] Update `README.md` with what this step changes for users (services, URLs, endpoints, commands, env vars).

**Done when:** CI is green on `main`.

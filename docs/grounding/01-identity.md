# Grounding 01 — Identity, authentication and authorization (Boundary)

- **Pinned commit:** `ce31f08ab89ec2079949af6c229cd1490859af54` (`main`) = the working tree.
- **Date:** 2026-12-17.
- Re-pinned from d0263eb; see section 15.
- **Sources read (authoritative):** `internal/auth/` (all), `internal/config/{config,profiles,catalog,environment}.go`, `internal/aws/{sts,session}.go`, `internal/aws/endpoint*.go`, `internal/lambda/client.go`, `internal/cmd/{root,cli,auth_options,config_commands,config_sync,prompt,audit}.go`, identity parts of `internal/cmd/{start_session,join_session,exec_session,stop_session,close_investigation,close_all_sessions,credentials_ocm,credentials_renewal,session_close_hook}.go`, `lambda/create-investigation/{handler,close_requests}.py` (validation and authorization parts), `lambda/common/investigation_store.py` (provenance tags only), `lambda/common/boundary_observability.py` (log-context allowlist only), `deploy/account/{oidc,github-oidc,main,variables}.tf`, `deploy/account/modules/shared-iam/*.tf`, `deploy/regional/{iam,iam-content,iam-content-files,account-iam,account-handoff,lambda-create-investigation,variables}.tf`, `deploy/modules/pagerduty-create-investigation/main.tf` (role only), `hcp-terraform/rosa-boundary/{main.tf,terraform.auto.tfvars}` (identity variables only), `hcp-terraform/aws-creds/rosa-boundary-monitoring/{main,iam}.tf` (identity facts only).
- **Tests read:** `lambda/create-investigation/test_handler.py` (auth parts), `lambda/create-investigation/test_invocation_transports.py`, `tests/unit/test_close_authorization_contract.py`, `deploy/account/tests/shared-iam.tftest.hcl`, `deploy/regional/tests/iam-ownership.tftest.hcl`, `internal/config/environment_test.go`, the token-cache and browser tests in `internal/auth/oidc_test.go`, test names in `internal/{auth,aws,config,cmd}/*_test.go`.
- **Hints read (not authoritative):** `docs/architecture/{cli-authentication,config-discovery,overview,domain-taxonomy}.md`, `docs/configuration/{aws-iam-policies,keycloak-realm-setup,profile-catalog,lambda-powertools}.md`, `docs/runbooks/{user-access-guide,troubleshooting}.md` (changed passages only), `openwiki/architecture/identity-and-access.md`, `openwiki/integrations/keycloak-deployment.md`, `lambda/create-investigation/README.md`, `deploy/account/README.md` (one line).
- **Previous grounding consulted as checklist only:** `old/01-kc.md`, `old/02-id1.md`, `old/03-id2.md`, `old/00-parent.md`.

## 1. Scope

**In scope:** the external OIDC issuer as source sees it; CLI sign-in flows and the token cache; CLI profiles, the profile catalog and config discovery; the STS `AssumeRoleWithWebIdentity` role assumptions; SigV4 Lambda invocation and how the ID token travels; the create-investigation Lambda's token validation and front-door authorization, plus the per-action authorization of the close actions; trust policies of every IAM role in the repository; every permission statement of the human-assumed roles (`sre-shared`, `lambda-invoker`) and of the GitHub-federated publisher roles; which operations are per-person and which are group-wide; mid-workflow credential expiry.

**Out of scope (owner pointers):**

| Topic | Owner |
|---|---|
| Access-point/task provisioning, handover rules, task-definition registration, `create-investigation-lambda` execution-role statements | Domain 02 (provisioning) |
| Close/finalization flow, close records, reaper Lambdas and their role statements | Domain 03 (teardown/close) |
| Task role and execution role statements, container runtime, OCM credentials inside the task | Domain 04 (runtime) |
| Audit artifacts, bucket policies, audit CLI behaviour | Audit domain |
| Trusted Actions identity (OCM-based) | Trusted Actions domains |
| Terraform/HCP inventory beyond identity variables | Infrastructure-inventory domains |

## 2. Vocabulary

Terms are aligned with `docs/architecture/domain-taxonomy.md` where that document defines them; the defining cite is always source.

| Term | Meaning in source | Synonyms / legacy names | Defining cite |
|---|---|---|---|
| **Caller** | The person whose ID token accompanies the current request; the Lambda derives identity only from validated claims (`sub`, `preferred_username`), never from the body | "requester" (close records), "user" (handler variable names `user_sub`, `username`; handler log messages no longer name the caller, see section 9) | `lambda/create-investigation/handler.py:L204-L209`, `lambda/create-investigation/handler.py:L357-L365` |
| **Investigation creator** | Identity recorded on the EFS access point at creation as tags `oidc_sub` and `username` | "original creator" (`original_creator_sub` in close requests) | `lambda/create-investigation/handler.py:L525-L527`, `lambda/common/investigation_store.py:L188-L196`, `lambda/create-investigation/close_requests.py:L623` |
| **Session creator** (task owner) | Identity recorded on the ECS task as tags `oidc_sub` and `<ABAC_TAG_KEY>` | "owner" (variable in `verify_handover`), "task owner" | `lambda/create-investigation/handler.py:L909-L912`, `lambda/create-investigation/handler.py:L719-L721` |
| **Close requester** | `sub` of the caller of a close action, stored as `requester_sub` | — | `lambda/create-investigation/close_requests.py:L627-L628` |
| **`owner`** — **two meanings** | (a) Lambda create response field `owner` = the *caller's* `preferred_username` (display name); (b) local variable in `verify_handover` = the existing task's ABAC tag value | The taxonomy says to avoid unqualified *owner* | (a) `lambda/create-investigation/handler.py:L322`; (b) `lambda/create-investigation/handler.py:L720` |
| **ID token** | The OIDC `id_token` returned by the issuer's token endpoint; the only token the CLI keeps (the `access_token` field is decoded and discarded) | "OIDC token", "Boundary token" | `internal/auth/oidc.go:L30-L35`, `internal/auth/oidc.go:L256-L260` |
| **Issuer** | `<keycloak_url without trailing slash>/realms/<realm>` | "Keycloak URL + realm"; the code and config keys still say `keycloak_*` although no Keycloak is deployed by the repo | `internal/auth/token.go:L43-L48`, `lambda/create-investigation/handler.py:L468-L469` |
| **ABAC tag key** | Name of the `principal_tags` entry and of the ECS task tag compared by IAM; default `uuid` | `abac_tag_key` (Terraform), `ABAC_TAG_KEY` (Lambda env) | `deploy/regional/variables.tf:L270-L274`, `lambda/create-investigation/handler.py:L88` |
| **Required groups** | Lambda-side list; the caller must hold at least one in `groups` or `realm_access.roles` | `required_groups`, `REQUIRED_GROUPS` | `lambda/create-investigation/handler.py:L87`, `lambda/create-investigation/handler.py:L211-L218` |
| **Required OIDC role** | IAM-side value required in the STS request tag `roles` | `required_oidc_role`; distinct from *required groups* even when both name the same string | `deploy/account/modules/shared-iam/oidc.tf:L45-L47` |
| **Role** — **two meanings** | (a) an AWS IAM role; (b) a realm role / group claim value in the token | The taxonomy also separates TA catalog roles | (a) `deploy/account/modules/shared-iam/oidc.tf:L19-L21`; (b) `lambda/create-investigation/handler.py:L216-L218` |
| **IAM role session** | Temporary credentials from `AssumeRoleWithWebIdentity`; not the Boundary session and not a shell | "STS session" | `internal/aws/sts.go:L32-L37`, `internal/aws/sts.go:L62-L67` |
| **Session** — **two meanings** | (a) Boundary session = one ECS task (session ID = task ID); (b) STS role session name | Legacy CLI verb "task"; `session start`/`session stop` are rejected with migration guidance | (a) `internal/cmd/start_session.go:L99-L100`; (b) `internal/cmd/cli.go:L118`; legacy `internal/cmd/cli.go:L358-L366` |
| **Invoker role** | IAM role assumed to call `lambda:InvokeFunction` on the create-investigation Lambda | `lambda-invoker`, `invoker_role_arn` | `deploy/account/modules/shared-iam/lambda-invoker.tf:L9-L11` |
| **SRE role** | Single shared IAM role assumed for ECS/EFS/SSM calls | `sre-shared`, `SHARED_ROLE_ARN`, `sre_role_arn`, "shared role" | `deploy/account/modules/shared-iam/oidc.tf:L19-L21`, `lambda/create-investigation/handler.py:L280` |
| **Profile** | Named set of saved deployment settings; holds no tokens or credentials and no ROSA cluster | "deployment profile", "named profile" | `internal/config/profiles.go:L17-L34` |
| **Active profile** | `active_profile` in `config.yaml`; used when `--profile` is absent | — | `internal/config/profiles.go:L167-L182` |
| **Profile catalog** | Version-1 YAML document of profiles fetched from an explicit HTTPS URL | "catalog" (not the Trusted Actions catalog) | `internal/config/catalog.go:L93-L118` |
| **Managed profile** | Local profile tracked to a catalog by two SHA-256 digests (source URL, last imported profile) | `managed_profiles` | `internal/config/catalog.go:L30-L35` |
| **Config discovery** | Lambda action `get_config`, answered before any token handling | `get_config`, "auto-discover" | `lambda/create-investigation/handler.py:L120-L121` |
| **Holder** | `sub` attached to the investigation through an active ECS Exec shell, observed from SSM sessions, not from the task's creator tag | `holder_sub` | `lambda/create-investigation/close_requests.py:L342`, `tests/unit/test_close_authorization_contract.py:L18-L22` |

## 3. Actors and principals

| Actor | Identity / credential it acts with | How obtained | Lifetime | Cite |
|---|---|---|---|---|
| Operator (SRE) at the CLI | OIDC ID token from the profile's issuer and client | Browser authorization-code + PKCE (default) or device authorization grant | Until JWT `exp`; reused from cache until `exp − 30 s`. Issuer-set lifetime is **UNVERIFIED** from source | `internal/auth/oidc.go:L76-L102`, `internal/auth/token.go:L21` |
| CLI as invoker | STS session of `<prefix>-lambda-invoker`, session name `rosa-boundary-invoker` (or `rosa-boundary-config-init`) | `AssumeRoleWithWebIdentity`, anonymous STS client | Requested 900 s | `internal/cmd/cli.go:L120-L123`, `internal/cmd/root.go:L101-L104`, `internal/cmd/config_commands.go:L178` |
| CLI as SRE | STS session of `<prefix>-sre-shared`, session name `rosa-boundary-session` or `rosa-boundary-<sanitized owner>` | Same call | Requested 3600 s | `internal/cmd/cli.go:L117-L119`, `internal/cmd/start_session.go:L127-L130`, `internal/cmd/start_session.go:L148` |
| `session-manager-plugin` child/exec | The SRE-role STS credentials injected as `AWS_*` environment variables; ambient AWS credential sources are stripped. The same environment is built for the child-process form used by `session exec` | Passed by the CLI | Fixed at launch; not refreshed | `internal/aws/session.go:L182-L212`, `internal/aws/session.go:L58-L64`, `internal/aws/session.go:L113-L117`, `internal/cmd/exec_session.go:L162-L166` |
| create-investigation Lambda | Execution role `<prefix>-create-investigation-lambda` | Lambda service trust | Service-managed | `deploy/account/modules/shared-iam/lambda-create-investigation.tf:L2-L9`, `deploy/regional/lambda-create-investigation.tf:L88` |
| Audit operator | Ambient AWS credentials from the default chain; no Boundary sign-in, no role assumed by the CLI | Outside the repository (docs name a `rosa-boundary-audit-reader` IAM role; not defined in any Terraform here) | External | `internal/cmd/audit.go:L39`, `internal/cmd/audit.go:L92`, `internal/cmd/cli.go:L99-L101` |
| GitHub Actions publisher workflow | STS session of `<prefix>-publisher-<key>` | GitHub OIDC token, `aud = sts.amazonaws.com`, exact `sub` | Role ceiling `content_publisher_session_duration` (default 3600 s) | `deploy/account/modules/shared-iam/content-publishing.tf:L38-L58`, `deploy/account/variables.tf:L189-L193` |
| External metrics collector | STS session of `<prefix>-metrics-read` (optional) | `sts:AssumeRole` from allowlisted role ARNs | Ceiling `metrics_read_session_duration` (default 3600 s) | `deploy/account/modules/shared-iam/metrics-read.tf:L18-L31` |
| AWS services | Service-trusted roles (ECS tasks, Lambda, S3, Bedrock, EFS/S3 Files) | Service principals | Service-managed | see section 8.2 |
| Profile-catalog host | Optional bearer token read from stdin, sent only to the catalog URL, not saved | `--token-stdin` | Per invocation | `internal/cmd/config_sync.go:L33-L41`, `internal/config/catalog.go:L64-L66` |

## 4. Entities and identifiers

| Entity / identifier | Format / pattern | Minted by | Consumed by | Cardinality and relationships | Cite |
|---|---|---|---|---|---|
| IAM OIDC provider (primary) | `url = keycloak_issuer_url`; one audience `oidc_client_id` (default `rosa-boundary-sre`); one thumbprint | `deploy/account` | Trust policies of `sre-shared` and `lambda-invoker`; regional root looks it up by URL | Exactly one per account root | `deploy/account/oidc.tf:L2-L11`, `deploy/account/variables.tf:L254-L257`, `deploy/regional/account-iam.tf:L45-L47` |
| IAM OIDC providers (stage, prod) | Optional; created when `stage_keycloak_issuer_url` / `prod_keycloak_issuer_url` ≠ `""`; client ID and thumbprint then required | `deploy/account` | Extra trust statements; extra Lambda verifiers | 0..1 each; up to three issuers per deployment | `deploy/account/oidc.tf:L13-L51` |
| GitHub Actions OIDC provider | Issuer `https://token.actions.githubusercontent.com`, audience fixed `sts.amazonaws.com`, no pinned thumbprint; created, referenced or adopted | `deploy/account` (mode by `create_github_actions_oidc_provider`, default `true`) | Publisher role trust | One per account (AWS limit stated in comment) | `deploy/account/github-oidc.tf:L21-L40`, `deploy/account/github-oidc.tf:L48-L63` |
| Issuer URL | `<keycloak_url>/realms/<realm>`; Terraform splits `keycloak_issuer_url` by regex into `KEYCLOAK_URL` and `KEYCLOAK_REALM` | Config | CLI endpoints, cache scoping, Lambda verifier | CLI defaults: realm `EmployeeIDP`, client `rosa-boundary-sre` | `internal/auth/oidc.go:L133-L135`, `deploy/regional/lambda-create-investigation.tf:L41-L43`, `internal/config/profiles.go:L347-L349` |
| OIDC endpoints used | `/protocol/openid-connect/auth`, `/token`, `/auth/device` (CLI); `/protocol/openid-connect/certs` (Lambda JWKS) | — | CLI, Lambda | Keycloak-shaped paths are hard-coded | `internal/auth/oidc.go:L134-L135`, `internal/auth/device.go:L48`, `internal/auth/device.go:L58`, `lambda/create-investigation/handler.py:L475` |
| Claim `sub` | Non-blank string | Issuer | Lambda (required), task tag `oidc_sub`, access-point tag `oidc_sub`, close records, CLI ownership checks | One per token; the CLI's and Lambda's person key | `lambda/create-investigation/handler.py:L205-L207`, `internal/cmd/close_investigation.go:L581-L597` |
| Claim `aud` | Must equal the client ID of the matched issuer | Issuer | STS trust condition `<provider-domain>:aud`; Lambda verifier `audience` | — | `deploy/account/modules/shared-iam/oidc.tf:L39-L41`, `lambda/create-investigation/handler.py:L474` |
| Claims `groups` / `realm_access.roles` | List of strings; flat `groups` used if non-empty, else `realm_access.roles` | Issuer | Lambda group check | Caller needs ≥ 1 of `REQUIRED_GROUPS` | `lambda/create-investigation/handler.py:L213-L218`, `lambda/create-investigation/handler.py:L248-L254` |
| Claim `https://aws.amazon.com/tags` | Object with `principal_tags` (map key → list of strings) and `transitive_tag_keys` (list) | Issuer | STS (session tags; not in repo code), Lambda (ABAC value), CLI (diagnostic only) | Lambda requires exactly one non-blank value under `principal_tags[ABAC_TAG_KEY]` | `internal/aws/sts.go:L144-L147`, `lambda/create-investigation/handler.py:L230-L243` |
| `principal_tags.uuid` | For the IAM allowlist: lowercase UUID regex `^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`; Lambda additionally parses it as a UUID for the optional `ActorUUID` log property | Issuer | IAM `aws:RequestTag/uuid`, `aws:PrincipalTag/uuid`; Lambda | "the corporate UUID, not OIDC sub" (source comment) | `deploy/account/modules/shared-iam/variables.tf:L21-L27`, `lambda/create-investigation/handler.py:L266-L275` |
| `principal_tags.roles` | String value compared to `required_oidc_role` (default `ai-sd-sre`) | Issuer | IAM `aws:RequestTag/roles` | Tag key constant `roles` in the CLI | `deploy/account/variables.tf:L211-L214`, `internal/aws/sts.go:L22` |
| Claims `email`, `preferred_username` | Strings; `username = preferred_username`, falling back to `email`, falling back to `"unknown"` | Issuer | Display, access-point tag `username`, response `owner`, logs | Not used as an identity key unless `ABAC_TAG_KEY == "username"` and the tag is absent | `lambda/create-investigation/handler.py:L208-L209`, `lambda/create-investigation/handler.py:L238-L239` |
| IAM role names | `<role_name_prefix>-<suffix>`; prefix defaults to `<project>-<stage>`; prefix ≤ 36 chars | `deploy/account` | Regional root looks each up by name | See section 8.2 | `deploy/account/main.tf:L36-L38`, `deploy/account/variables.tf:L107-L115`, `deploy/regional/account-iam.tf:L3-L33` |
| Derived invoker role ARN (CLI) | `arn:aws:iam::<account>:role/<project>-<environment>-lambda-invoker` (partition `aws` and the default prefix are hard-coded) | CLI `config init` auto-discovery | First STS call of discovery | Matches Terraform only when `role_name_prefix` is the default. `<environment>` is the canonical token (`prod`, `stage`, `dev`) produced by `config init` normalization before derivation | `internal/cmd/prompt.go:L102-L105`, `internal/cmd/config_commands.go:L153-L157`, `internal/cmd/config_commands.go:L177`, `internal/cmd/configure_test.go:L395-L404` |
| Derived Lambda name (CLI) | `<project>-<environment>-create-investigation` | CLI | Discovery invoke | Equals Terraform `function_name` | `internal/cmd/prompt.go:L107-L110`, `deploy/regional/lambda-create-investigation.tf:L86` |
| STS role session name | `rosa-boundary-invoker`, `rosa-boundary-session`, `rosa-boundary-config-init`, `rosa-boundary-sre`, or `rosa-boundary-` + owner with chars outside `[A-Za-z0-9-_.@]` replaced by `-`, owner part truncated to 64 | CLI | STS | Fixed strings except the `session create` second assumption | `internal/cmd/cli.go:L118-L122`, `internal/cmd/config_commands.go:L178`, `internal/cmd/start_session.go:L127-L130`, `internal/cmd/start_session.go:L459-L477` |
| Profile name | `^[a-zA-Z0-9][a-zA-Z0-9._-]*$` | Operator or catalog | `--profile`, `active_profile` | Unique key in `profiles` map | `internal/config/profiles.go:L43`, `internal/cmd/config_commands.go:L22` |
| Profile file | `${XDG_CONFIG_HOME:-$HOME/.config}/rosa-boundary/config.yaml`; dir `0700`, file `0600`; keys `active_profile`, `profiles`, `managed_profiles` | CLI | CLI | One file; one document; opened with `O_NOFOLLOW` and `O_NONBLOCK` (a symlink fails at open), then the open descriptor must be a regular file | `internal/config/config.go:L29-L43`, `internal/config/profiles.go:L45-L51`, `internal/config/profiles.go:L73`, `internal/config/profiles.go:L86-L92`, `internal/config/profiles.go:L276` |
| Profile fields | `account_id`, `environment`, `project`, `aws_region`, `keycloak_url`, `keycloak_realm`, `ocm_url`, `oidc_client_id`, `oidc_use_device_code` (YAML bool), `lambda_function_name`, `invoker_role_arn`, `sre_role_arn`, `ecs_cluster_name`, `efs_filesystem_id` | — | — | Unknown fields rejected on read | `internal/config/profiles.go:L19-L34`, `internal/config/profiles.go:L124-L129` |
| Token cache file | `${XDG_CACHE_HOME:-$HOME/.cache}/rosa-boundary/token-cache`; JSON `{issuer, client_id, token}`; dir `0700`. Read through an `os.OpenRoot` handle on the cache directory; written as a temp file `.token-cache-*` in that directory and renamed over the entry, so a link at the cache path is replaced, not followed. No explicit file mode is set in source any more (the mode is whatever `os.CreateTemp` gives; Go standard-library behaviour, not stated in repository source) | CLI | CLI | One file, one token: a different issuer or client overwrites or ignores it | `internal/auth/token.go:L18`, `internal/auth/token.go:L37-L41`, `internal/auth/token.go:L55-L65`, `internal/auth/token.go:L123-L161`, `internal/config/config.go:L47-L61`; test `internal/auth/oidc_test.go:L18-L45` |
| Catalog URL | HTTPS, non-empty host, no userinfo, no query, no fragment, path not ending in `/`; redirects not followed; body ≤ 1 MiB | Operator | `config sync-profiles` | Source identity = SHA-256 of the URL string | `internal/config/catalog.go:L43-L49`, `internal/config/catalog.go:L57-L59`, `internal/config/catalog.go:L67-L70`, `internal/config/catalog.go:L83-L90` |
| Catalog profile validation | account `^[0-9]{12}$`; region `^[a-z]{2}(?:-[a-z]+)+-[0-9]+$`; filesystem `^fs-[0-9a-f]+$`; both role ARNs must be in `account_id`; `keycloak_url` HTTPS with path `^(?:/[a-zA-Z0-9_-]+)*/?$`; `ocm_url` empty or one of three canonical URLs | — | — | All fields but `ocm_url`, `oidc_use_device_code` required | `internal/config/catalog.go:L22-L28`, `internal/config/catalog.go:L153-L183` |
| Callback listener | `127.0.0.1:8400`, path `/callback`; default redirect URI `http://localhost:8400/callback` | CLI | Issuer redirect | One per browser sign-in | `internal/auth/callback.go:L12`, `internal/auth/callback.go:L84-L88`, `internal/auth/oidc.go:L128-L131` |
| Lambda event shape | `{"headers": {"x-oidc-token": <ID token>}, "body": "<JSON string>"}`; `get_config` sends empty headers | CLI | Handler | — | `internal/lambda/client.go:L181-L184`, `internal/lambda/client.go:L287`, `internal/lambda/client.go:L427` |
| Close action names | `close_session`, `request_close`, `close_status`, `register_auto_close`, `cancel_auto_close` | Constant | Handler dispatch | Any other `action` value except `get_config` → 400 | `lambda/create-investigation/close_requests.py:L97`, `lambda/create-investigation/handler.py:L135-L136` |

## 5. States and transitions

### 5.1 ID token (CLI view)

| State | Transition | Trigger | Actor | Guard | Cite |
|---|---|---|---|---|---|
| absent → cached | Acquire and save | Any authenticated command, `login`, `config init` auto-discovery | CLI | Token parses, `exp > now + 30 s`; a save failure only warns | `internal/auth/oidc.go:L93-L101` |
| cached → reused | Cache hit | Authenticated command without `--force` | CLI | Cache entry's `issuer` and `client_id` equal the profile's; `now < exp − 30 s` | `internal/auth/token.go:L73-L82`, `internal/auth/token.go:L99-L111` |
| cached → ignored | Scope mismatch or legacy unscoped file | Different profile issuer/client | CLI | Returns empty; file left in place until the next save overwrites it | `internal/auth/token.go:L75-L82` |
| cached → removed | Unparseable JWT in cache | Read | CLI | File deleted (through the cache-directory root handle) | `internal/auth/token.go:L87-L97` |
| cached → expired (not removed) | `now ≥ exp − 30 s` | Read | CLI | Returns empty; new sign-in follows | `internal/auth/token.go:L99-L104` |
| cached → cleared → re-acquired | STS rejects the cached token | `isAuthError` true, token came from cache, not forced | CLI | Error text contains `ExpiredToken`, `InvalidClientTokenId`, or `InvalidIdentityToken` without `claim`/`principal`/`tag`; one retry | `internal/cmd/root.go:L121-L138`, `internal/cmd/root.go:L149-L164` |
| any → replaced | `login --force`; `config init` auto-discovery always forces | Operator | CLI | — | `internal/cmd/config_commands.go:L349`, `internal/cmd/config_commands.go:L173` |

### 5.2 Token as seen by the Lambda (stateless per invocation)

| Outcome | Guard | Status | Cite |
|---|---|---|---|
| accepted | RS256 signature from the JWKS of a configured issuer, matching `iss`/`aud`, required `sub`, zero clock skew | continues | `lambda/create-investigation/handler.py:L473-L478` |
| rejected | `InvalidTokenError` or `JWKSFetchError` (logged without detail) | 401 `Invalid or expired token` | `lambda/create-investigation/handler.py:L481-L489`, `lambda/create-investigation/handler.py:L198-L202` |

Test evidence of the rejected set: untrusted issuer, wrong audience, `exp` in the past, future `nbf`, missing `exp`, missing or blank `sub`, `RS512`, unknown `kid`, right `kid` signed by another provider `lambda/create-investigation/test_handler.py:L130-L148`.

### 5.3 STS credentials

| State | Transition | Trigger | Guard | Cite |
|---|---|---|---|---|
| none → issued | `AssumeRoleWithWebIdentity` | Command pre-run, `session create` step 2, close-service construction, OCM renewal, `config init` | `900 ≤ DurationSeconds ≤ 3600` checked client-side before the call | `internal/aws/sts.go:L48-L53`, `internal/aws/sts.go:L62-L67` |
| issued → expired | Wall clock passes `Expiration` | — | No CLI timer; close-service and OCM-renewal paths compare expiry before reuse | `internal/cmd/close_investigation.go:L176-L181`, `internal/cmd/credentials_renewal.go:L207-L227` |
| expired → re-issued | Re-assume | Close service `refreshIfExpired`; `renewalAWS.credentials` | OCM renewal additionally requires the new token's `sub` to equal the original | `internal/cmd/close_investigation.go:L186-L201`, `internal/cmd/credentials_renewal.go:L229-L248` |

### 5.4 Profile and catalog tracking

| State | Transition | Trigger | Guard | Cite |
|---|---|---|---|---|
| no profile → saved | `config init` | Operator | Name valid; not existing unless `--overwrite` (+ typed `yes` or `--yes`); `--environment` resolves to `prod`, `stage` or `dev` (see T4 step 1); role ARNs in `account_id` | `internal/cmd/config_commands.go:L93-L109`, `internal/cmd/config_commands.go:L223-L231` |
| saved → active | First profile added, `--use`, or `config use-profile` | Operator | Profile exists | `internal/config/profiles.go:L197-L199`, `internal/cmd/config_commands.go:L290-L299` |
| absent → managed | `config sync-profiles` | Operator | New names need no approval | `internal/config/catalog.go:L205-L215`, `internal/config/catalog.go:L241-L249` |
| managed, unchanged → updated | Sync from the same URL | Operator | Tracked source digest equals this URL's; local digest equals baseline; no account or issuer change | `internal/config/catalog.go:L211-L233` |
| any existing → overwritten | Sync with `--overwrite` | Operator | Approval reasons: `unmanaged local profile`, `managed by another catalog URL`, `locally modified profile`, `deployment identity change`; any unapproved reason blocks the whole save | `internal/config/catalog.go:L216-L232`, `internal/cmd/config_sync.go:L59`, `internal/cmd/config_sync.go:L83-L85` |

Sync never selects an active profile and never removes one `internal/config/catalog.go:L240-L241`.

## 6. Data-flow traces

### T1 — `rosa-boundary login` (browser PKCE, default)

1. Pre-run returns before any role assumption for `login` `internal/cmd/cli.go:L99-L101`.
2. `runLogin` resolves the profile (flag `--use-device-code` only), requires `keycloak_url` `internal/cmd/config_commands.go:L329-L341`.
3. `GetTokenWithOptions` returns the cached token unless `--force` `internal/auth/oidc.go:L77-L82`.
4. CLI generates a 32-byte verifier, S256 challenge and 16-byte `state` `internal/auth/oidc.go:L185-L204`.
5. CLI starts the listener on `127.0.0.1:8400` with a 120 s deadline, then opens the browser (`open` / `xdg-open` / `rundll32`); the opener first requires the URL to parse as an absolute `http`/`https` URL with a host and passes the re-serialized URL as a single argument; on any opener failure the CLI prints the URL `internal/auth/oidc.go:L143-L161`, `internal/auth/oidc.go:L264-L281`; test `internal/auth/oidc_test.go:L70-L77`.
6. Authorization request parameters: `client_id`, `response_type=code`, `redirect_uri`, `scope=openid profile email`, `state`, `code_challenge`, `code_challenge_method=S256` `internal/auth/oidc.go:L207-L218`.
7. Callback handler rejects an `error` parameter, a missing `code`, or a `state` mismatch `internal/auth/callback.go:L56-L78`.
8. CLI posts `grant_type=authorization_code`, `code`, `redirect_uri`, `client_id`, `code_verifier` to the token endpoint (30 s HTTP timeout, no client secret) and takes `id_token` only `internal/auth/oidc.go:L221-L261`.
9. CLI rejects a token that does not parse or expires within 30 s, then writes the scoped cache entry `internal/auth/oidc.go:L93-L101`.
10. Output: nothing on success in text mode; JSON `{"profile", "authenticated": true}`; the token is not printed `internal/cmd/config_commands.go:L353-L356`.

### T2 — Device authorization flow

1. Selected when the resolved `OIDCUseDeviceCode` is true `internal/auth/oidc.go:L85-L86`.
2. POST `client_id`, `scope=openid profile email`, `code_challenge`, `code_challenge_method=S256` to `<issuer>/protocol/openid-connect/auth/device` `internal/auth/device.go:L48-L58`.
3. Response must have `device_code`, `user_code` (≤ 128 chars), `0 < expires_in ≤ 3600`, an `http`/`https` `verification_uri` (≤ 2048 chars) that does not contain the device code, and no control characters `internal/auth/device.go:L65-L75`.
4. Challenge line (URL and user code) goes to stderr `internal/auth/device.go:L76-L78`, `internal/auth/oidc.go:L104-L110`.
5. Poll the token endpoint with `grant_type=urn:ietf:params:oauth:grant-type:device_code`, `device_code`, `client_id`, `code_verifier`; interval from the response (default 5 s; must not exceed `expires_in`); `slow_down` adds 5 s; `access_denied`, `expired_token` and anything else end the flow `internal/auth/device.go:L79-L123`.
6. Same expiry check and cache write as T1 step 9.

### T3 — Profile resolution (every authenticated command)

1. Profile selection: `--profile`, else `active_profile`; environment variables cannot select a profile `internal/config/profiles.go:L165-L182`.
2. Per key: explicit flag → `ROSA_BOUNDARY_<KEY>` environment variable → saved value → default `internal/config/profiles.go:L309-L320`.
3. Defaults: `environment=prod`, `project=rosa-boundary`, `keycloak_realm=EmployeeIDP`, `oidc_client_id=rosa-boundary-sre`; no default for account, region, issuer URL, role ARNs, ECS cluster, filesystem `internal/config/profiles.go:L341-L356`.
4. `oidc_use_device_code`: flag → `ROSA_BOUNDARY_OIDC_USE_DEVICE_CODE` → saved → `false` `internal/config/profiles.go:L326-L340`.
5. Required settings checked before sign-in; both role ARNs must match `^arn:aws[a-z-]*:iam::([0-9]{12}):role/.+$` with the profile's `account_id` `internal/cmd/cli.go:L147-L152`, `internal/cmd/cli.go:L166-L180`.

### T4 — `config init` with auto-discovery (default `--auto-discover=true`)

1. Seed values from flags or prompts; issuer default `https://auth.redhat.com/auth`, realm `EmployeeIDP`, client `rosa-boundary-sre`; an existing profile or environment is not inherited `internal/cmd/config_commands.go:L110-L125`, `internal/cmd/configure_test.go:L19`. After the required-setting and account-ID checks, `--environment` (default `prod`) is normalized case-insensitively and with surrounding whitespace trimmed: `production`/`prod`/`prd` → `prod`, `staging`/`stage`/`stg` → `stage`, `dev` → `dev`; any other value, including empty, is an input error before sign-in. The canonical token is what is saved and what the derived invoker role and Lambda names use. Normalization is called only from `config init`; profile resolution, `ROSA_BOUNDARY_ENVIRONMENT` and catalog import do not call it `internal/cmd/config_commands.go:L153-L157`, `internal/config/environment.go:L12-L32`, `internal/config/profiles.go:L343`, `internal/config/catalog.go:L153-L160`; tests `internal/config/environment_test.go:L8-L35`, `internal/cmd/configure_test.go:L93-L115`.
2. Device flow only when `--use-device-code=true` was explicitly passed; the preference is saved `internal/cmd/auth_options.go:L43-L48`, `internal/cmd/config_commands.go:L166-L167`.
3. Forced fresh sign-in `internal/cmd/config_commands.go:L169-L176`.
4. Assume the derived invoker role with session name `rosa-boundary-config-init`, 900 s `internal/cmd/config_commands.go:L177-L181`.
5. Invoke the derived Lambda with `{"action":"get_config"}` and no token header `internal/cmd/config_commands.go:L182-L185`, `internal/lambda/client.go:L420-L438`.
6. If the response's region, issuer URL, realm or client ID is non-empty and differs from the seed, fail `internal/cmd/config_commands.go:L240-L252`; test `internal/cmd/cli_test.go:L565`.
7. Copy discovered Lambda name, invoker and SRE role ARNs, ECS cluster and filesystem; require the last three `internal/cmd/config_commands.go:L189-L221`.
8. Check role accounts, add and save the profile `internal/cmd/config_commands.go:L223-L231`.

With `--auto-discover=false` no sign-in and no AWS call occur; all of issuer, Lambda name, role ARNs, cluster and filesystem must be supplied `internal/cmd/config_commands.go:L126-L137`.

### T5 — `config sync-profiles`

1. `--url` required; `--profile` rejected `internal/cmd/config_sync.go:L26-L32`.
2. Optional bearer from stdin: ≤ 8192 bytes, pattern `^[a-zA-Z0-9._~+/-]+=*$` `internal/cmd/config_sync.go:L14`, `internal/cmd/config_sync.go:L33-L41`.
3. GET without following redirects, 30 s timeout, 200 only, ≤ 1 MiB `internal/config/catalog.go:L60-L85`.
4. Decode: one YAML mapping with exactly `version: 1` and non-empty `profiles`; strict field types; unknown or duplicate fields rejected; each profile validated `internal/config/catalog.go:L93-L151`.
5. Plan, print, block or save as in section 5.4 `internal/cmd/config_sync.go:L50-L93`.
6. No Boundary sign-in and no AWS call happen in this command (it is under `config`) `internal/cmd/cli.go:L99-L101`.

### T6 — Role selection in the command pre-run

| Command | Role assumed in pre-run | Session name | Duration | Extra required settings | Cite |
|---|---|---|---|---|---|
| `investigation create`, `session create`, `investigation close --status` | invoker | `rosa-boundary-invoker` | 900 s | `invoker_role_arn`, `lambda_function_name` (+ `ecs_cluster_name` for `session create`) | `internal/cmd/cli.go:L120-L126` |
| every other authenticated command (`session list/join/exec/upload/close/credentials`, `investigation list`, `investigation close`) | SRE | `rosa-boundary-session` | 3600 s | `sre_role_arn`; `efs_filesystem_id` for `investigation list` and `investigation close`, else `ecs_cluster_name`; invoker settings also for `session join --auto-close` and non-dry-run `investigation close` | `internal/cmd/cli.go:L127-L146` |
| `config *`, `login`, `audit *`, `version`, help, completion | none | — | — | — | `internal/cmd/cli.go:L61-L63`, `internal/cmd/cli.go:L99-L101` |

The pre-run stores `{Config, IDToken, Credentials}` in a process-global `internal/cmd/cli.go:L156-L163`, `internal/cmd/root.go:L25-L30`.

### T7 — `AssumeRoleWithWebIdentity` (both roles)

1. CLI builds an STS client with anonymous credentials in the profile region `internal/aws/sts.go:L55-L60`.
2. Inputs: `RoleArn`, `RoleSessionName`, `WebIdentityToken` = ID token, `DurationSeconds` `internal/aws/sts.go:L62-L67`.
3. The CLI passes no session tags; tags come from the token's `https://aws.amazon.com/tags` claim, processed by STS (**UNVERIFIED** from source: STS behaviour; the trust policy's `sts:TagSession` and `aws:RequestTag/*` conditions are what the repository declares) `internal/aws/sts.go:L42-L47`, `deploy/account/modules/shared-iam/oidc.tf:L31-L48`.
4. STS evaluates the trust statement for the token's provider: `<provider-domain>:aud` equals the client ID; when enabled, `aws:RequestTag/uuid` in `allowed_uuids`; when enabled, `aws:RequestTag/roles` equals `required_oidc_role` `deploy/account/modules/shared-iam/oidc.tf:L37-L49`.
5. On an `InvalidParameterValue` whose message contains "transitive tag key" and "must be included", and only if the token lists `roles` in `transitive_tag_keys` but not in `principal_tags`, the CLI substitutes a "missing the required ROSA Boundary role claim" message; every other error passes through `internal/aws/sts.go:L109-L132`, `internal/aws/sts.go:L137-L140`, `internal/aws/sts.go:L152-L160`.
6. Output: access key, secret, session token, expiry; empty values are an error `internal/aws/sts.go:L77-L95`.

### T8 — SigV4 Lambda invocation with the ID token

1. CLI builds a Lambda SDK client with the invoker-role credentials `internal/lambda/client.go:L226-L233`.
2. `Invoke` on the configured function name with payload `{"headers":{"x-oidc-token": <ID token>},"body": "<request JSON>"}`; the SDK signs the request (SigV4); the Function URL is not used `internal/lambda/client.go:L238-L251`, `internal/lambda/client.go:L287`.
3. IAM authorizes `lambda:InvokeFunction` on that one function ARN `deploy/regional/iam.tf:L285-L293`.
4. A non-200 `statusCode` in the handler's reply becomes a `ResponseError` carrying the handler's `error` text `internal/lambda/client.go:L267-L275`.

### T9 — Lambda front door (order of checks, every invocation)

| # | Check | Failure | Cite |
|---|---|---|---|
| 1 | Body parses as a JSON object | 400 | `lambda/create-investigation/handler.py:L112-L118` |
| 2 | `action == "get_config"` → return config; no token read, no verifier built | — | `lambda/create-investigation/handler.py:L120-L121` |
| 3 | Token present: header `x-oidc-token`, else `Authorization: Bearer …` | 401 | `lambda/create-investigation/handler.py:L125-L133` |
| 4 | `action`, if present, is one of the five close actions | 400 `Unsupported action` | `lambda/create-investigation/handler.py:L135-L136` |
| 5 | Required environment set (`KEYCLOAK_URL`, `KEYCLOAK_REALM`, `KEYCLOAK_CLIENT_ID`, `ECS_CLUSTER`, `TASK_DEFINITION`, `SUBNETS`, `SECURITY_GROUP`, `EFS_FILESYSTEM_ID`, `SHARED_ROLE_ARN`) | 500 | `lambda/create-investigation/handler.py:L141-L156` |
| 6 | `REQUIRED_GROUPS` non-empty | 500 | `lambda/create-investigation/handler.py:L158-L160` |
| 7 | `investigation_id` and `cluster_id` present | 400 | `lambda/create-investigation/handler.py:L162-L168` |
| 8 | `task_timeout` range (create only; owned by domain 02) | 400 | `lambda/create-investigation/handler.py:L172-L186` |
| 9 | Both identifiers match `^[a-zA-Z0-9][a-zA-Z0-9_-]*$`, length 1–64 | 400 | `lambda/create-investigation/handler.py:L189-L194`, `lambda/create-investigation/handler.py:L447-L459` |
| 10 | Token verifies (section 5.2) | 401 | `lambda/create-investigation/handler.py:L198-L202` |
| 11 | `sub` is a non-blank string | 401 `Missing OIDC subject` | `lambda/create-investigation/handler.py:L205-L207` |
| 12 | Exactly one non-blank string under `principal_tags[ABAC_TAG_KEY]`; only when `ABAC_TAG_KEY == "username"` and the tag is absent does `preferred_username` substitute | 403 `Missing required ABAC claim: <key>` | `lambda/create-investigation/handler.py:L230-L243` |
| 13 | At least one of `REQUIRED_GROUPS` in the caller's groups | 403; the body echoes the caller's `groups` list | `lambda/create-investigation/handler.py:L248-L254` |
| 14 | Close action → `handle_close_action(action, body, sub, username)`; else create | — | `lambda/create-investigation/handler.py:L262-L264` |

Checks 12 and 13 run for close actions too, including `close_status` `lambda/create-investigation/handler.py:L260-L264`; test for the group check on `close_session` `lambda/create-investigation/test_handler.py:L334-L341`.

**Event parsing and transports.** The handler reads only `event['body']` (a JSON string) and `event['headers']`; it has no HTTP router and does not branch on the event shape. Before the first check it binds per-invocation log context (`function_request_id`, `cold_start`), which is not a check and cannot fail the request. A direct SDK invocation and a Function-URL-shaped event (`version: 2.0`, `routeKey`, `requestContext.http`) return the same proxy response for `get_config` (200), a close action without a token (401), a `null` body (400) and malformed JSON (400) `lambda/create-investigation/handler.py:L107-L133`, `lambda/common/boundary_observability.py:L46-L52`; test `lambda/create-investigation/test_invocation_transports.py:L12-L27`. Event keys, headers and the body are not logged; test `lambda/create-investigation/test_handler.py:L515-L525`.

**Verifier construction.** One verifier per distinct `(issuer, client)` pair with a non-empty issuer: primary `KEYCLOAK_URL/realms/KEYCLOAK_REALM` + `KEYCLOAK_CLIENT_ID`, then the stage pair, then the prod pair; combined with `JWTVerifier.any_of`; cached for the life of the warm container by `lru_cache(maxsize=1)` `lambda/create-investigation/handler.py:L464-L478`. How `any_of` selects a verifier, and JWKS caching and refresh, are inside the Powertools layer (**UNVERIFIED** from repository source); tests show a token from an untrusted issuer is rejected without a JWKS fetch, one JWKS fetch per issuer is reused across validations, and a token with an unknown `kid` causes no refetch at first but does once the test clock has advanced 301 s `lambda/create-investigation/test_handler.py:L87-L94`, `lambda/create-investigation/test_handler.py:L192-L215`.

### T10 — Per-action authorization of the close actions (identity = validated `sub`)

| Action | Authorization rule beyond the front door | Failure | Cite |
|---|---|---|---|
| `close_session` | `sub` present; task belongs to the named investigation (task ID, `startedBy`, `cluster_id`, `investigation_id`, `access_point_id` tags, non-empty `oidc_sub`); task `RUNNING`; `createdAt + (task_timeout or 8 h)` has passed; no attached shell and complete shell evidence. No comparison between requester and session creator. The Lambda role then calls `ecs:StopTask` with reason `Idle session close requested by <sub>` | 403 / 400 / 409 | `lambda/create-investigation/close_requests.py:L515-L556` |
| `request_close` | Observed state `active` (a shell attached) → 409 regardless of requester; otherwise `authorize_close(observation, sub, explicit = trigger == "cli_close")`; `trigger` is a body field defaulting to `cli_close` | 409 (active, unknown), 403 | `lambda/create-investigation/close_requests.py:L559-L580` |
| `register_auto_close` | `authorize_close(observation, sub)` (not explicit): idle → allowed; active → only the holder | 409 (unknown), 403 `not_holder` | `lambda/create-investigation/close_requests.py:L664-L683` |
| `cancel_auto_close` | Only the `requester_sub` stored in the intent | 403 | `lambda/create-investigation/close_requests.py:L714-L728` |
| `close_status` | None beyond the front door | 503 on read failure | `lambda/create-investigation/close_requests.py:L736-L754` |

`authorize_close` matrix: state not `active`/`idle` → deny (`unknown`); empty `sub` → deny; `idle` → allow any; `sub == holder_sub` → allow; `explicit` → allow (`authorized_sre`); else deny (`not_holder`) `lambda/create-investigation/close_requests.py:L333-L346`. The investigation creator has no special standing `tests/unit/test_close_authorization_contract.py:L395-L398`. The same matrix is evaluated again by the reaper before it mutates anything (owned by domain 03) `tests/unit/test_close_authorization_contract.py:L1-L7`.

### T11 — `session create` (two role assumptions)

1. Pre-run: ID token + invoker credentials (T6, T7).
2. Lambda create call with the ID token (T8, T9) `internal/cmd/start_session.go:L82-L95`.
3. SRE role ARN = profile `sre_role_arn`, else the Lambda's `role_arn`; must be in the profile's account `internal/cmd/start_session.go:L108-L118`.
4. Session name `rosa-boundary-<sanitized Lambda owner>` (fallback `rosa-boundary-sre`) `internal/cmd/start_session.go:L127-L130`.
5. `assumeRoleWithRetryOptions` again for the SRE role, 3600 s; it reuses the cached ID token if still valid, otherwise starts a new sign-in `internal/cmd/start_session.go:L142-L151`, `internal/cmd/root.go:L108-L119`.
6. Subsequent ECS/SSM calls use the SRE credentials `internal/cmd/start_session.go:L154-L160`.

### T12 — `session join` and `session close` (per-person decisions in the CLI)

1. `session join`: the CLI decodes `sub` from the ID token STS already accepted and refuses unless it equals the task's `oidc_sub` tag; IAM separately enforces the ABAC tag on `ecs:ExecuteCommand` `internal/cmd/join_session.go:L77-L83`, `internal/cmd/join_session.go:L117-L125`.
2. `session close <id>`: if the task's `oidc_sub` equals the caller's `sub`, the CLI calls `ecs:StopTask` directly with the SRE role; otherwise it calls the Lambda action `close_session` through a freshly assumed invoker role `internal/cmd/stop_session.go:L91-L113`; test `internal/cmd/stop_session_test.go:L63`.
3. `CloseIdleSession` first calls `get_config` and requires `supports_close_session: true` `internal/lambda/client.go:L350-L366`, `lambda/create-investigation/handler.py:L1051`.
4. `session close --all` and credential-session discovery filter tasks by `oidc_sub == sub` in the CLI `internal/cmd/close_all_sessions.go:L51`, `internal/aws/ecs.go:L187-L192`.
5. `session exec <session-id> -- COMMAND` (added since d0263eb) runs with the SRE-role credentials from the pre-run: describe the task, wait for `RUNNING` and the exec agent, call `ecs:ExecuteCommand`, then run the plugin as a child with the process's stdin/stdout/stderr. Unlike `session join`, the command path contains no comparison of the token `sub` with the task's `oidc_sub` tag; the per-person decision is left to the IAM ABAC condition on `ecs:ExecuteCommand` (A-ID-5). The command is wrapped as `runuser -u sre -- bash -c <script>` `internal/cmd/exec_session.go:L93-L109`, `internal/cmd/exec_session.go:L125-L166`, `internal/cmd/exec_session.go:L180-L186`, `internal/cmd/cli.go:L550-L551`.

### T13 — Mid-workflow credential expiry

| Situation | Behaviour in source | Cite |
|---|---|---|
| Cached ID token within 30 s of `exp` at the next token use | Treated as absent; a new sign-in runs in the selected flow | `internal/auth/token.go:L99-L104` |
| STS rejects a cached token | One forced re-login and retry | `internal/cmd/root.go:L121-L138` |
| Attached shell outlives the SRE credentials | The plugin holds the credentials it was started with; nothing in the CLI replaces them or ends the shell at expiry | `internal/aws/session.go:L58-L64`, `internal/aws/session.go:L182-L212` |
| Close-service call after a long shell | The close service is built late; its deadline is the earlier of STS expiry and `exp − 30 s`; when passed, the invoker role is assumed again (possibly with a new sign-in) | `internal/cmd/session_close_hook.go:L31-L35`, `internal/cmd/close_investigation.go:L203-L214`, `internal/cmd/close_investigation.go:L176-L181` |
| `investigation close --wait` | Never re-authenticates; stops at the outcome, 30 minutes, or the credential deadline | `internal/cmd/close_investigation.go:L45`, `internal/cmd/close_investigation.go:L321-L331`; test `internal/cmd/close_gate_test.go:L458` |
| OCM renewal helper needs a new connection | Re-assumes the SRE role when remaining lifetime ≤ 20 s + 100 s; login bounded to 3 minutes; refuses if the new `sub` differs from the original | `internal/cmd/credentials_renewal.go:L30-L31`, `internal/cmd/credentials_renewal.go:L207-L248`; test `internal/cmd/credentials_renewal_test.go:L268` |
| Command without a terminal | Whole-command deadline 5 minutes unless `--timeout` or `--auto-renew` | `internal/cmd/cli.go:L68-L86` |

## 7. Resource lifecycle

| Resource kind | Created by / when | Mutated by | Destroyed by / when | What survives | Cite |
|---|---|---|---|---|---|
| Token cache file | First successful sign-in | Each later sign-in replaces the directory entry (temp file + rename; one slot); a failed write or rename removes the temp file | STS-rejection retry (`ClearToken`); unparseable content | Expired tokens stay on disk until replaced | `internal/auth/token.go:L123-L174`, `internal/auth/token.go:L87-L104`; test `internal/auth/oidc_test.go:L47-L68` |
| Profile file | `config init`, `config sync-profiles` | Same, plus `config use-profile`; atomic temp-file + rename | No delete command in source | — | `internal/config/profiles.go:L256-L295` |
| STS credentials | Each assumption | — | Expiry; held in process memory and in the plugin's environment only | Not written to disk by the CLI | `internal/aws/sts.go:L186-L192`, `internal/aws/session.go:L207-L211` |
| Callback listener | Per browser sign-in | — | After the first callback or 120 s; 2 s shutdown | — | `internal/auth/callback.go:L99-L113`, `internal/auth/oidc.go:L146-L147` |
| IAM roles, OIDC providers | `deploy/account` | Regional roots attach inline policies; non-legacy regions suffix policy names with `-<region>` | Terraform | Regional root released the identities with `removed { destroy = false }` | `deploy/regional/account-iam.tf:L3-L8`, `deploy/regional/account-handoff.tf:L1-L42` |
| Lambda verifier and JWKS cache | First token validation in a container | Library-internal refresh | Container recycle | — | `lambda/create-investigation/handler.py:L464-L466` |

## 8. Junction assertions

### 8.1 Assertions

| ID | Assertion | Class | Enforced where | Test evidence |
|---|---|---|---|---|
| A-ID-1 | Only a web-identity token from a registered provider whose `aud` equals that provider's client ID can assume `sre-shared` or `lambda-invoker` | `[IAM-enforced]` | `deploy/account/modules/shared-iam/oidc.tf:L26-L50`, `deploy/account/modules/shared-iam/lambda-invoker.tf:L16-L38` | `deploy/account/tests/shared-iam.tftest.hcl:L61-L79` |
| A-ID-2 | The two human roles have identical trust policies | `[convention-only]` (two copies of the same expression) | `deploy/account/modules/shared-iam/lambda-invoker.tf:L13-L86` | Equality asserted `deploy/account/tests/shared-iam.tftest.hcl:L63` |
| A-ID-3 | When `enable_oidc_group_enforcement` (default `true`), assumption requires request tag `roles` = `required_oidc_role` (default `ai-sd-sre`) | `[IAM-enforced]` | `deploy/account/modules/shared-iam/oidc.tf:L45-L47`, `deploy/account/variables.tf:L207-L214` | `deploy/account/tests/shared-iam.tftest.hcl:L68-L72` |
| A-ID-4 | When `enable_uuid_allowlist` (default `false`), assumption requires request tag `uuid` ∈ `allowed_uuids`; an empty list with the switch on fails the plan | `[IAM-enforced]` + plan precondition | `deploy/account/modules/shared-iam/oidc.tf:L42-L44`, `deploy/account/modules/shared-iam/oidc.tf:L100-L104` | `deploy/account/tests/shared-iam.tftest.hcl:L130-L135` |
| A-ID-5 | `ecs:ExecuteCommand` on a task requires `ecs:ResourceTag/<abac_tag_key>` = `aws:PrincipalTag/<abac_tag_key>` | `[IAM-enforced]` | `deploy/regional/iam.tf:L202-L213` | `deploy/regional/tests/iam-ownership.tftest.hcl:L105-L114` |
| A-ID-6 | Direct `ecs:StopTask` by an SRE requires the same tag equality and is limited to tasks of the deployment's ECS cluster | `[IAM-enforced]` | `deploy/regional/iam.tf:L214-L222` | `deploy/regional/tests/iam-ownership.tftest.hcl:L105-L114` |
| A-ID-7 | The Lambda's `ABAC_TAG_KEY` and the IAM condition key come from the same variable `abac_tag_key` | `[convention-only]` (single variable), tested | `deploy/regional/lambda-create-investigation.tf:L58`, `deploy/regional/iam.tf:L210` | `deploy/regional/tests/iam-ownership.tftest.hcl:L323-L335` |
| A-ID-8 | The invoker role's only identity-policy permission is `lambda:InvokeFunction` on the create-investigation function | `[IAM-enforced]` | `deploy/regional/iam.tf:L285-L293` | none found for exclusivity |
| A-ID-9 | `get_config` is answered to any principal that can invoke the function, without an application token | `[code-enforced]` (ordering) | `lambda/create-investigation/handler.py:L120-L121`, `lambda/create-investigation/handler.py:L1041-L1062` | `lambda/create-investigation/test_handler.py:L3378-L3394`, `lambda/create-investigation/test_handler.py:L182-L189` |
| A-ID-10 | Every action other than `get_config` requires a verifiable ID token: RS256, trusted issuer, matching audience, unexpired, `sub` present | `[code-enforced]` | `lambda/create-investigation/handler.py:L473-L489` | `lambda/create-investigation/test_handler.py:L130-L148` |
| A-ID-11 | Every action other than `get_config` requires membership in at least one required group | `[code-enforced]` | `lambda/create-investigation/handler.py:L248-L254` | `lambda/create-investigation/test_handler.py:L151-L165`, `lambda/create-investigation/test_handler.py:L334-L341` |
| A-ID-12 | In `uuid` mode a display name is never substituted for the ABAC value; zero, blank, non-string or multiple values are refused | `[code-enforced]` | `lambda/create-investigation/handler.py:L236-L243` | `lambda/create-investigation/test_handler.py:L228-L235`, `lambda/create-investigation/test_handler.py:L218-L225` |
| A-ID-13 | Identity used by close actions comes from validated claims, not from the request body | `[code-enforced]` | `lambda/create-investigation/handler.py:L375-L376` | `internal/cmd/close_gate_test.go:L357` (client side) |
| A-ID-14 | A close request is refused while a shell is attached; when idle any authenticated group member may request close; creator status confers nothing | `[code-enforced]` | `lambda/create-investigation/close_requests.py:L572-L580`, `lambda/create-investigation/close_requests.py:L333-L346` | `tests/unit/test_close_authorization_contract.py:L395-L398`, `tests/unit/test_close_authorization_contract.py:L412` |
| A-ID-15 | Only the recorder of an auto-close intent may cancel it | `[code-enforced]` | `lambda/create-investigation/close_requests.py:L726-L728` | none found in the files read |
| A-ID-16 | `session join` is refused in the CLI unless token `sub` equals the task's `oidc_sub` | `[code-enforced]` (client-side; IAM enforces only the ABAC tag) | `internal/cmd/join_session.go:L117-L125` | none found in the files read |
| A-ID-17 | STS durations are explicit: 900 s invoker, 3600 s SRE; values outside 900–3600 are refused before the call | `[code-enforced]` | `internal/cmd/root.go:L101-L104`, `internal/aws/sts.go:L51-L53` | `internal/aws/sts_test.go:L15` |
| A-ID-18 | Role ceilings: invoker `max_session_duration = 3600`; SRE `oidc_session_duration`, validated 3600–43200, default 3600 | `[IAM-enforced]` | `deploy/account/modules/shared-iam/lambda-invoker.tf:L11`, `deploy/account/modules/shared-iam/oidc.tf:L21`, `deploy/account/modules/shared-iam/variables.tf:L13-L19` | `deploy/account/tests/shared-iam.tftest.hcl:L76` |
| A-ID-19 | A cached token is used only for the issuer and client it was saved for | `[code-enforced]` | `internal/auth/token.go:L73-L82` | `internal/auth/device_test.go:L157` |
| A-ID-20 | Role ARNs used by the CLI must belong to the profile's `account_id`, including a role ARN returned by the Lambda | `[code-enforced]` | `internal/cmd/cli.go:L150-L152`, `internal/cmd/start_session.go:L116-L118` | `internal/cmd/cli_test.go:L510` |
| A-ID-21 | Discovery cannot change the bootstrap issuer, realm, client or region | `[code-enforced]` | `internal/cmd/config_commands.go:L240-L252` | `internal/cmd/cli_test.go:L565` |
| A-ID-22 | The plugin runs with the assumed SRE credentials only; ambient `AWS_PROFILE`, key and config-file variables are removed | `[code-enforced]` | `internal/aws/session.go:L187-L211` | `internal/aws/session_test.go:L1` (file; specific test not opened) |
| A-ID-23 | Publisher roles are assumable only by a GitHub token with `aud = sts.amazonaws.com` and exact `sub = repo:<repository>:ref:refs/heads/<branch>` | `[IAM-enforced]` | `deploy/account/modules/shared-iam/content-publishing.tf:L45-L58` | not opened (`deploy/account/tests/content-publishing.tftest.hcl:L1`) |
| A-ID-24 | The Function URL requires SigV4 (`AWS_IAM`) and its resource policy names the invoker role for `lambda:InvokeFunctionUrl` | `[IAM-enforced]` | `deploy/regional/lambda-create-investigation.tf:L119-L145` | `docs/architecture/config-discovery.md:L34` points to mocked tests |
| A-ID-25 | SRE-role `elasticfilesystem:DeleteAccessPoint` is allowed only on access points tagged `ManagedBy = rosa-boundary-lambda` whose `AuditCloseVerified` equals `AuditCloseSeal`, the latter present | `[IAM-enforced]` | `deploy/regional/iam.tf:L236-L250` | not opened |
| A-ID-26 | Profiles hold no tokens or credentials | `[code-enforced]` (struct has no such field; unknown fields rejected) | `internal/config/profiles.go:L17-L34`, `internal/config/profiles.go:L124-L129` | `internal/config/profiles_test.go:L84` |
| A-ID-27 | Staging and production authenticate against Red Hat EmployeeIDP and no Boundary-owned Keycloak serves a deployed flow `[maintainer-stated 2026-11-09]` | `[documented-not-enforced]` | Workspace definitions set `keycloak_issuer_url` to the EmployeeIDP realm `hcp-terraform/rosa-boundary/main.tf:L286-L289`, `hcp-terraform/rosa-boundary/main.tf:L827-L830`; no Keycloak deployment exists in the tree | none |
| A-ID-28 | `uuid` is the only reliable person identifier; `preferred_username` is display data `[maintainer-stated 2026-11-09]` | `[code-enforced]` in `uuid` mode (A-ID-12); source also treats `sub` as a person key (see Q-ID-2) | `lambda/create-investigation/handler.py:L240-L243` | `lambda/create-investigation/test_handler.py:L218-L225` |
| A-ID-29 | `session exec` reaches a task only through `ecs:ExecuteCommand` with the SRE role; the CLI adds no `sub` comparison on this path, so the ABAC tag equality of A-ID-5 is the only per-person gate | `[IAM-enforced]` (no client-side check, unlike A-ID-16) | `internal/cmd/exec_session.go:L93-L109`, `internal/cmd/exec_session.go:L151-L154`, `deploy/regional/iam.tf:L202-L213` | none found for identity on this path (`internal/cmd/exec_session_test.go:L61` exercises the wire command with a replaced exec function) |
| A-ID-30 | `config init` saves only a canonical deployment environment (`prod`, `stage`, `dev`); an unrecognized value fails before sign-in and before any role or Lambda name is derived | `[code-enforced]` (this command only; other writers of `environment` are not normalized) | `internal/cmd/config_commands.go:L153-L157`, `internal/config/environment.go:L26-L32` | `internal/config/environment_test.go:L8-L35`, `internal/cmd/configure_test.go:L93-L115` |
| A-ID-31 | The token cache is read and removed relative to the cache directory and replaced by rename, so a link placed at the cache path is neither followed for writing nor left in place | `[code-enforced]` | `internal/auth/token.go:L55-L65`, `internal/auth/token.go:L137-L159` | `internal/auth/oidc_test.go:L18-L45` |
| A-ID-32 | The create-investigation handler's log messages for token validation, ABAC-claim denial and group denial carry no username, `sub`, ABAC value or group list; event keys, headers and body are not logged | `[code-enforced]` | `lambda/create-investigation/handler.py:L242-L250`, `lambda/create-investigation/handler.py:L107-L118` | `lambda/create-investigation/test_handler.py:L515-L525` |

### 8.2 All IAM roles: trust and owner pointer

| Role name | Trust (principal; action; conditions) | Human-facing | Statements owned by | Cite |
|---|---|---|---|---|
| `<prefix>-sre-shared` | `Federated` primary (+ stage, + prod) OIDC provider; `sts:AssumeRoleWithWebIdentity`, `sts:TagSession`; `StringEquals` `<domain>:aud`, optional `aws:RequestTag/uuid`, optional `aws:RequestTag/roles` | yes | this file, 8.3 | `deploy/account/modules/shared-iam/oidc.tf:L19-L98` |
| `<prefix>-lambda-invoker` | same | yes | this file, 8.4 | `deploy/account/modules/shared-iam/lambda-invoker.tf:L9-L86` |
| `<prefix>-publisher-<key>` | `Federated` GitHub provider; `sts:AssumeRoleWithWebIdentity`; `StringEquals` `:aud`, `:sub` | no (CI) | this file, 8.5 | `deploy/account/modules/shared-iam/content-publishing.tf:L38-L58` |
| `<prefix>-metrics-read` (optional) | `AWS` = `metrics_read_trusted_principal_arns`; `sts:AssumeRole`; no condition | no (external collector) | this file, 8.5 | `deploy/account/modules/shared-iam/metrics-read.tf:L18-L38` |
| `<prefix>-create-investigation-lambda` | `Service: lambda.amazonaws.com`; no condition | no | Domains 02 and 03 | `deploy/account/modules/shared-iam/lambda-create-investigation.tf:L2-L13` |
| `<prefix>-reap-tasks-lambda` | `Service: lambda.amazonaws.com` | no | Domain 03 | `deploy/account/modules/shared-iam/lambda-reap-tasks.tf:L2-L13` |
| `<prefix>-reap-investigations-lambda` | `Service: lambda.amazonaws.com` | no | Domain 03 | `deploy/account/modules/shared-iam/lambda-reap-investigations.tf:L2-L19` |
| `<prefix>-execution-role` | `Service: ecs-tasks.amazonaws.com` | no | Domain 04 | `deploy/account/modules/shared-iam/iam.tf:L11-L22` |
| `<prefix>-task-role` | `Service: ecs-tasks.amazonaws.com` | no (it is the identity inside a session) | Domain 04 | `deploy/account/modules/shared-iam/iam.tf:L23-L30` |
| `<prefix>-bedrock-invocation-logging` | `Service: bedrock.amazonaws.com`; `aws:SourceAccount`, `ArnLike aws:SourceArn` per source region | no | Audit / inventory | `deploy/account/modules/shared-iam/bedrock-logging.tf:L12-L28` |
| `<prefix>-s3-replication-role` (optional) | `Service: s3.amazonaws.com`; no condition | no | Audit / inventory | `deploy/account/modules/shared-iam/iam.tf:L2-L10` |
| `<prefix>-content-replication-role` | `Service: s3.amazonaws.com`; no condition | no | Inventory (content) | `deploy/account/modules/shared-iam/content-publishing.tf:L78-L89` |
| `<project>-<stage>-content-files-<region>` | `Service: elasticfilesystem.amazonaws.com`; `aws:SourceAccount`, `ArnLike aws:SourceArn` `s3files` file systems | no | Inventory (content) | `deploy/regional/iam-content-files.tf:L3-L20` |
| PagerDuty creator role (`<name[0:32]>-<sha8>-<region>`) | `Service: lambda.amazonaws.com` | no | PagerDuty / provisioning domain | `deploy/modules/pagerduty-create-investigation/main.tf:L39-L51` |
| PagerDuty intake role | not read | no | PagerDuty domain | `deploy/modules/pagerduty-intake/main.tf:L103` |
| `rosa-boundary-audit-reader` | Not defined in any Terraform in the repository; named only in docs | yes (auditor) | External precondition | `deploy/account/README.md:L6`, `docs/runbooks/audit-log-access.md:L9` |
| `hcp-tf-rosa-boundary-monitoring-default-plan`, `…-default-apply` (monitoring account; root added since d0263eb) | Created by the private module `aws-dynamic-creds/tfe` v`0.0.15`; trust is not declared in this repository (**UNVERIFIED**). The root's policies reference the `app.terraform.io` IAM OIDC provider; the module call scopes the role group to the one workspace `rosa-boundary-monitoring-aws-creds`. Attached policies: plan = IAM read of that provider, the two roles and the two policies; apply = the same plus `iam:UpdateOpenIDConnectProviderThumbprint` on the provider | no (HCP Terraform runs) | Domain 07 (infrastructure inventory), like the stage and prod `aws-creds` roots, which this file does not list | `hcp-terraform/aws-creds/rosa-boundary-monitoring/main.tf:L16-L21`, `hcp-terraform/aws-creds/rosa-boundary-monitoring/main.tf:L32-L55`, `hcp-terraform/aws-creds/rosa-boundary-monitoring/iam.tf:L1-L50` |

### 8.3 `sre-shared` permissions (inline policy `ecs-exec-abac<suffix>`)

`<suffix>` is empty in the legacy policy region and `-<region>` elsewhere `deploy/regional/account-iam.tf:L7`.

| Sid | Actions | Resource | Condition | Scope | Cite |
|---|---|---|---|---|---|
| `ExecuteCommandOnCluster` | `ecs:ExecuteCommand` | the ECS cluster ARN | none | group-wide (grants no task access alone) | `deploy/regional/iam.tf:L195-L201` |
| `ExecuteCommandOnOwnedTasks` | `ecs:ExecuteCommand` | `*` | `StringEquals ecs:ResourceTag/<key> = ${aws:PrincipalTag/<key>}` | **per-person** | `deploy/regional/iam.tf:L202-L213` |
| `StopOwnedTasks` | `ecs:StopTask` | `task/<ecs-cluster>/*` in this account and region | same equality | **per-person** | `deploy/regional/iam.tf:L214-L222` |
| `DescribeListAndCleanupECS` | `ecs:DescribeTasks`, `ecs:ListTasks`, `ecs:DescribeTaskDefinition`, `ecs:ListTaskDefinitions`, `ecs:DeregisterTaskDefinition` | `*` | none | group-wide | `deploy/regional/iam.tf:L223-L229` |
| `EFSReadAccessPoints` | `elasticfilesystem:DescribeAccessPoints` | the filesystem ARN | none | group-wide | `deploy/regional/iam.tf:L230-L235` |
| `EFSDeleteManagedAccessPoints` | `elasticfilesystem:DeleteAccessPoint` | `access-point/*` in this account and region | `StringEquals aws:ResourceTag/ManagedBy = rosa-boundary-lambda`, `aws:ResourceTag/AuditCloseVerified = ${aws:ResourceTag/AuditCloseSeal}`; `Null aws:ResourceTag/AuditCloseSeal = false` | group-wide, sealed-and-verified access points only | `deploy/regional/iam.tf:L236-L250` |
| `SSMSessionForECSExec` | `ssm:StartSession` | `arn:<p>:ecs:*:*:task/*`, `arn:<p>:ssm:*:*:document/AWS-StartInteractiveCommand` | none | group-wide at the SSM API | `deploy/regional/iam.tf:L251-L260` |
| `SSMMessagesForECSExec` | `ssmmessages:OpenDataChannel` | `*` | none | group-wide | `deploy/regional/iam.tf:L261-L267` |
| `KMSForECSExec` | `kms:Decrypt`, `kms:GenerateDataKey` | `*` | none | group-wide | `deploy/regional/iam.tf:L268-L274` |
| `ReadCloseReceipt` | `s3:GetObject` | `<audit-bucket>/_boundary-close/fsap-*/*.json` | none | group-wide | `deploy/regional/iam.tf:L275-L280` |

No command in `internal/cmd` calls `DeleteAccessPoint` or `DeregisterTaskDefinition`; the wrappers exist only in `internal/aws` `internal/aws/efs.go:L143-L145`, `internal/aws/ecs.go:L414-L416`.

### 8.4 `lambda-invoker` permissions

| Policy | Actions | Resource | Condition | Cite |
|---|---|---|---|---|
| inline `invoke-create-investigation<suffix>` | `lambda:InvokeFunction` | the create-investigation function ARN | none | `deploy/regional/iam.tf:L285-L293` |
| Lambda resource policy `AllowFunctionURLInvoke` | `lambda:InvokeFunctionUrl` (principal = invoker role ARN) | the function | `function_url_auth_type = AWS_IAM` | `deploy/regional/lambda-create-investigation.tf:L140-L145` |

### 8.5 Other non-service-assumed roles

| Role | Policy | Actions | Resource | Condition | Cite |
|---|---|---|---|---|---|
| `publisher-<key>` | `content-publish-<key><suffix>` | `s3:ListBucket` | content bucket | `StringLike s3:prefix` = own prefix, own prefix `*` | `deploy/regional/iam-content.tf:L95-L108` |
| | | `s3:PutObject`, `s3:DeleteObject`, `s3:AbortMultipartUpload` | `<content-bucket>/<own prefix>*` | none | `deploy/regional/iam-content.tf:L109-L121` |
| | | `kms:GenerateDataKey`, `kms:Decrypt` | regional `aws/s3` key | `StringLike kms:ViaService`, `kms:EncryptionContext:aws:s3:arn` | `deploy/regional/iam-content.tf:L122-L139` |
| `metrics-read` | `metrics-read<suffix>` (only when `enable_metrics_read_grant`, legacy policy region only) | `cloudwatch:ListMetrics`, `cloudwatch:GetMetricData`, `cloudwatch:GetMetricStatistics`, `tag:GetResources` | `*` | none | `deploy/regional/iam.tf:L22-L48` |

Publisher subjects by default: `openshift/ops-sop@master`, `openshift/managed-notifications@master`, `openshift-online/rosa-claude-plugins@main` `deploy/account/variables.tf:L176-L187`.

### 8.6 Per-person versus group-wide

| Operation | Gate | Person key | Result |
|---|---|---|---|
| Assume either human role | Trust policy | `roles` tag (and `uuid` if allowlisted) | group-wide |
| `get_config` | `lambda:InvokeFunction` | none | any invoker-role session |
| Create investigation / create session | Lambda front door | group; ABAC claim must exist | group-wide (handover rules: domain 02) |
| Open a shell (`session join`, `ecs:ExecuteCommand`) | IAM ABAC + CLI `sub` check | `<abac_tag_key>` (IAM), `sub` (CLI) | per-person |
| Run a command (`session exec`, `ecs:ExecuteCommand`) | IAM ABAC only | `<abac_tag_key>` (IAM) | per-person |
| Stop own task (`ecs:StopTask`) | IAM ABAC | `<abac_tag_key>` | per-person |
| Stop another creator's idle task | Lambda `close_session` | none beyond group | group-wide, conditional on timeout and no shell |
| List / describe tasks, task definitions, access points | IAM | none | group-wide |
| Request investigation close | Lambda `request_close` | none when idle | group-wide; nobody while a shell is attached |
| Register auto-close | Lambda | `sub` = holder when a shell is attached | per-person when held, else group-wide |
| Cancel auto-close | Lambda | `sub` = recorder | per-person |
| Close status, read close receipt | Lambda / IAM | none | group-wide |
| Audit commands | Ambient AWS credentials | external | outside Boundary identity |

## 9. Artifacts and evidence

| Artifact | Location / pattern | Writer | Reader | Retention / immutability | Cite |
|---|---|---|---|---|---|
| Token cache | `<cache dir>/rosa-boundary/token-cache` | CLI | CLI | Replaced per sign-in by temp file + rename; no explicit mode in source (see section 4) | `internal/auth/token.go:L123-L161` |
| Profile file | `<config dir>/rosa-boundary/config.yaml` | CLI | CLI | Atomic replace; mode `0600` | `internal/config/profiles.go:L256-L295` |
| Lambda log: headers | **Removed at ce31f08.** The `Event keys:` and redacted `Headers:` lines no longer exist; the handler logs neither event keys nor headers (the body parse now starts the handler) | Lambda | CloudWatch readers | Log-group retention (inventory domain) | `lambda/create-investigation/handler.py:L107-L118`; test `lambda/create-investigation/test_handler.py:L515-L525` |
| Lambda log: identity line | Now the fixed message `Token validated`; username, `sub` and ABAC value are no longer in the message | Lambda | same | same | `lambda/create-investigation/handler.py:L245` |
| Lambda log: denials | Fixed messages `Missing required ABAC tag` and `Required group not present`; no username, tag key or group list in the log (the 403 response bodies are unchanged) | Lambda | same | same | `lambda/create-investigation/handler.py:L242`, `lambda/create-investigation/handler.py:L250` |
| Lambda log: structured context | Powertools `Logger` (service `boundary-create-investigation` unless `POWERTOOLS_SERVICE_NAME` is set), stream stderr. Keys bound per invocation: `function_request_id`, `cold_start`; after the group check: `cluster_id`, `investigation_id`, `action` (`create` when absent). Keys pass an allowlist and an identifier pattern; no identity key (`sub`, username, uuid) is in the allowlist | Lambda | same | same | `lambda/create-investigation/handler.py:L68`, `lambda/create-investigation/handler.py:L256-L258`, `lambda/common/boundary_observability.py:L17-L52` |
| Lambda log: `close_action_accepted` | Logger record `Accepted close action` with extra fields `event`, `Action`, `ECSCluster`, `ClusterID`, `InvestigationID`, optional `RequestToken`, `TaskID`, `Status`, `Duplicate`, `Registered`, `Cancelled` (not for `close_status`); `ActorUsername` is included only when the username is a printable string of 1–256 characters. A refusal is logged as action and status code only | Lambda | same | same | `lambda/create-investigation/handler.py:L377-L399`, `lambda/create-investigation/handler.py:L350-L354` |
| EMF `TaskCreationRequests` | Optional metadata property `ActorUUID` (parsed `principal_tags.uuid`), not a dimension; emitted through the shared `observability.emit` | Lambda | CloudWatch | — | `lambda/create-investigation/handler.py:L266-L275`, `lambda/create-investigation/handler.py:L343-L347` |
| Close request / intent records | carry `requester_sub`, `requester_username`, `original_creator_sub` | Lambda | Reaper (domain 03) | Audit bucket (audit domain) | `lambda/create-investigation/close_requests.py:L623-L628`, `lambda/create-investigation/close_requests.py:L692-L693` |
| ECS `StopTask` reason | `Idle session close requested by <sub>` | Lambda | ECS task `stoppedReason` | — | `lambda/create-investigation/close_requests.py:L554-L555` |
| STS role session name | see section 4 | CLI | CloudTrail (**UNVERIFIED**: no CloudTrail configuration read in this domain) | — | `internal/cmd/cli.go:L118-L122` |
| 403 group-denial response body | includes the caller's own `groups` list | Lambda | CLI error text | — | `lambda/create-investigation/handler.py:L251-L254` |

## 10. Failure modes and partial states

| ID | Condition | Resulting state | Recovery in source | Cite |
|---|---|---|---|---|
| F-ID-1 | Port 8400 busy | Browser sign-in fails: `cannot start callback server` | none (device flow is a separate option) | `internal/auth/callback.go:L90-L93` |
| F-ID-2 | No callback within 120 s | `authentication timed out waiting for callback` | rerun | `internal/auth/oidc.go:L146`, `internal/auth/callback.go:L111-L112` |
| F-ID-3 | Token endpoint returns no `id_token` | Error naming OIDC client configuration | none | `internal/auth/oidc.go:L256-L258` |
| F-ID-4 | Issuer returns an already-expiring token (≤ 30 s) | Sign-in fails; nothing cached | none | `internal/auth/oidc.go:L93-L97`; test `internal/auth/oidc_test.go:L79` |
| F-ID-5 | Cache write fails (temp-file create, write, close or rename; for example the cache path is a directory) | Warning only; command continues with the token in memory; the temp file is removed and the previous entry is left as it was | next command signs in again | `internal/auth/oidc.go:L98-L100`, `internal/auth/token.go:L138-L159`; test `internal/auth/oidc_test.go:L47-L68` |
| F-ID-6 | Token valid at pre-run but expired before `session create` step 2 | Task already launched; second assumption triggers a new sign-in; on failure the error is wrapped with the created session ID | Wrapped error with session and cleanup context | `internal/cmd/start_session.go:L101-L106`, `internal/cmd/start_session.go:L148-L151` |
| F-ID-7 | Token lacks `roles` principal tag while listing it as transitive | STS `InvalidParameterValue`; CLI prints the role-claim message; not retried | none | `internal/aws/sts.go:L109-L132`; test `internal/aws/sts_test.go:L51` |
| F-ID-8 | STS rejects a fresh (non-cached) token | No retry; error `failed to assume AWS role via OIDC` | none | `internal/cmd/root.go:L122`, `internal/cmd/root.go:L140-L142` |
| F-ID-9 | Auto-discovery in a deployment whose `role_name_prefix` is not `<project>-<stage>`, or in a non-`aws` partition (a mistyped `--environment` no longer reaches this point; see F-ID-21) | Derived invoker ARN does not exist; discovery role assumption fails | `--auto-discover=false` with explicit settings | `internal/cmd/prompt.go:L102-L105`, `deploy/account/main.tf:L36-L38`, `internal/cmd/config_commands.go:L178-L181` |
| F-ID-10 | `preferred_username` longer than 50 characters at `session create` step 2 | Session name `rosa-boundary-` + up to 64 characters can exceed 64 characters in total; STS's own limit on `RoleSessionName` is not checked in source (**UNVERIFIED**: whether STS rejects) | none | `internal/cmd/start_session.go:L127-L130`, `internal/cmd/start_session.go:L469-L472` |
| F-ID-11 | A configured stage/prod issuer with an empty client ID, or the same issuer configured twice with different client IDs | Non-`get_config` requests return 500 before any JWKS fetch; `get_config` still answers | none at runtime | test `lambda/create-investigation/test_handler.py:L168-L189` |
| F-ID-12 | JWKS endpoint unreachable | 401 `Invalid or expired token`; log `OIDC signing keys unavailable`; indistinguishable from an invalid token for the caller | retry | `lambda/create-investigation/handler.py:L484-L486`; test `lambda/create-investigation/test_handler.py:L209-L214` |
| F-ID-13 | Group member whose token lacks the ABAC principal tag | 403 `Missing required ABAC claim`, for create and for every close action | none | `lambda/create-investigation/handler.py:L240-L243` |
| F-ID-14 | Investigation state unknown at a close action | 409 (retryable), not 403 | retry | `lambda/create-investigation/close_requests.py:L577-L580` |
| F-ID-15 | Invoker credentials or token expire during `investigation close --wait` | Wait ends with a credential-expiry reason; close continues server-side | `investigation close … --status --wait` | `internal/cmd/close_investigation.go:L326-L331` |
| F-ID-16 | SRE credentials expire while a shell is attached | No action in source; the plugin keeps its launch-time credentials | `session join` for new credentials if the connection is lost | `internal/aws/session.go:L58-L64` |
| F-ID-17 | OCM renewal re-login yields a different `sub` | Renewal refused: `authenticated Boundary identity changed` | none | `internal/cmd/credentials_renewal.go:L243-L246` |
| F-ID-18 | Profile file is a symlink (refused at open by `O_NOFOLLOW`, reported as `inspect config`), is not a regular file, has unknown fields, several documents, or a non-boolean `oidc_use_device_code` | Every command that loads profiles fails; file is not overwritten | Move the file aside and run `config init` | `internal/config/profiles.go:L63-L69`, `internal/config/profiles.go:L73-L92`, `internal/config/profiles.go:L117-L133`; test `internal/config/profiles_test.go:L128` |
| F-ID-19 | Catalog sync with any unapproved conflict | Nothing saved, including non-conflicting profiles | `--dry-run`, then `--overwrite` | `internal/cmd/config_sync.go:L83-L85` |
| F-ID-20 | Service-side `close_session` unsupported by an older deployment | CLI refuses rather than sending an action an older handler would treat as create | none | `internal/lambda/client.go:L347-L357` |
| F-ID-21 | `config init --environment` is not `prod`, `stage`, `dev` or an alias | Input error `unsupported environment`; no sign-in, no AWS call, nothing saved | rerun with a supported value | `internal/cmd/config_commands.go:L153-L157`, `internal/config/environment.go:L26-L32`; test `internal/cmd/configure_test.go:L93-L115` |
| F-ID-22 | The authorization URL is not an absolute `http`/`https` URL with a host | The browser opener returns an error without starting a process; the sign-in continues by printing the URL | open the printed URL manually | `internal/auth/oidc.go:L264-L268`, `internal/auth/oidc.go:L155-L157`; test `internal/auth/oidc_test.go:L70-L77` |
| F-ID-23 | The token-cache directory cannot be opened as a root, or the cache entry is a link that leaves the directory | Cache read returns an error; the token getter treats any read error as a cache miss and starts a sign-in, whose save then replaces the entry | automatic (new sign-in) | `internal/auth/token.go:L55-L71`, `internal/auth/oidc.go:L77-L82`; test `internal/auth/oidc_test.go:L18-L45` |

## 11. Configuration conditionals

| Variable / flag / env | Default | Effect on runtime behaviour | Cite |
|---|---|---|---|
| `keycloak_issuer_url` (account, regional) | none (required) | Primary provider URL; split into `KEYCLOAK_URL` / `KEYCLOAK_REALM` for the Lambda | `deploy/account/variables.tf:L245-L247`, `deploy/regional/lambda-create-investigation.tf:L41-L42` |
| `oidc_client_id` | `rosa-boundary-sre` | Provider audience, trust `:aud`, Lambda audience | `deploy/account/variables.tf:L254-L257`, `deploy/regional/variables.tf:L264-L268` |
| `keycloak_thumbprint` | none; `sensitive`, applied with `nonsensitive()` | Provider thumbprint | `deploy/account/variables.tf:L249-L252`, `deploy/account/oidc.tf:L5-L7` |
| `stage_keycloak_issuer_url`, `prod_keycloak_issuer_url` (+ client IDs, thumbprints) | `""` | Each non-empty URL adds a provider, a trust statement on both human roles, and a Lambda verifier | `deploy/account/oidc.tf:L13-L37`, `deploy/account/modules/shared-iam/oidc.tf:L51-L96`, `deploy/regional/lambda-create-investigation.tf:L61-L64` |
| `enable_oidc_group_enforcement` | `true` | Adds `aws:RequestTag/roles` to trust | `deploy/account/variables.tf:L207-L210` |
| `required_oidc_role` | `ai-sd-sre` | Value required in the `roles` tag | `deploy/account/variables.tf:L211-L214` |
| `enable_uuid_allowlist` / `allowed_uuids` | `false` / `[]` | Adds `aws:RequestTag/uuid` to trust | `deploy/account/variables.tf:L199-L206` |
| `oidc_session_duration` | `3600` | `sre-shared` `max_session_duration`; the CLI still requests 3600 | `deploy/account/variables.tf:L195-L198`, `internal/cmd/root.go:L103` |
| `role_name_prefix` / `account_role_name_prefix` | `""` → `<project>-<stage>` | Names of all shared roles; must match across account and regional roots | `deploy/account/main.tf:L36-L38`, `deploy/regional/account-iam.tf:L4` |
| `required_groups` (regional) | none; ≥ 1 non-blank entry required | Lambda `REQUIRED_GROUPS` | `deploy/regional/variables.tf:L300-L313` |
| `abac_tag_key` (regional) | `uuid` | IAM condition key and Lambda `ABAC_TAG_KEY`; `username` enables the display-name fallback | `deploy/regional/variables.tf:L270-L274`, `lambda/create-investigation/handler.py:L238-L239` |
| `create_github_actions_oidc_provider`, `adopt_existing_resources` | `true`, `false` | Create, reference or import the GitHub provider | `deploy/account/github-oidc.tf:L33-L39`, `deploy/account/github-oidc.tf:L68-L72` |
| `content_publisher_sources` | three repositories | One publisher role and subject per key | `deploy/account/variables.tf:L176-L187` |
| `enable_metrics_read_role` / `enable_metrics_read_grant` | `false` | Optional collector role and its grant | `deploy/account/variables.tf:L152-L156`, `deploy/regional/iam.tf:L22-L23` |
| `--profile` | active profile | Selects the saved profile | `internal/cmd/cli.go:L33` |
| `--use-device-code` / `ROSA_BOUNDARY_OIDC_USE_DEVICE_CODE` / `oidc_use_device_code` | `false` | Selects the device flow | `internal/cmd/cli.go:L36`, `internal/config/profiles.go:L326-L340` |
| `ROSA_BOUNDARY_<KEY>` | unset | Overrides a saved profile value for one invocation; cannot select a profile | `internal/config/profiles.go:L313-L315` |
| `XDG_CONFIG_HOME`, `XDG_CACHE_HOME` | `~/.config`, `~/.cache` | Location of profile and token files | `internal/config/config.go:L30-L37`, `internal/config/config.go:L48-L55` |
| `--timeout` | none with a terminal; 5 min without | Whole-command deadline, including sign-in | `internal/cmd/cli.go:L68-L86` |
| `login --force` | `false` | Ignore the cache | `internal/cmd/cli.go:L290` |
| `config init --auto-discover` | `true` | Sign in, assume the derived invoker role, call `get_config` | `internal/cmd/config_commands.go:L48`, `internal/cmd/config_commands.go:L168` |
| `config init --environment` | `prod` | Accepts `prod`/`production`/`prd`, `stage`/`staging`/`stg`, `dev` (case-insensitive); saves the canonical token, which feeds the derived invoker role ARN and Lambda name | `internal/cmd/config_commands.go:L40`, `internal/cmd/config_commands.go:L111`, `internal/config/environment.go:L12-L20` |
| `POWERTOOLS_SERVICE_NAME` (Lambda env) | unset → `boundary-create-investigation` | Service name on the handler's structured log records; whether Terraform sets it is not recorded in this domain | `lambda/common/boundary_observability.py:L23-L33`, `lambda/create-investigation/handler.py:L68` |
| `LOCALSTACK_ENDPOINT` | — | Read only in builds with the LocalStack build tag; must be loopback HTTP; release builds use standard endpoints | `internal/aws/endpoint_localstack.go:L10-L20`, `internal/aws/endpoint.go:L5-L6` |

**Workspace definitions.** Both `deploy/account` workspace definitions set `keycloak_issuer_url = https://auth.redhat.com/auth/realms/EmployeeIDP`, `oidc_client_id = rosa-boundary-sre`, `oidc_session_duration = 3600`, `enable_uuid_allowlist = false`, `enable_oidc_group_enforcement = true`, `required_oidc_role = ai-sd-sre`, and still carry a non-empty `allowed_uuids` value `hcp-terraform/rosa-boundary/main.tf:L286-L326`, `hcp-terraform/rosa-boundary/main.tf:L827-L867`. The `deploy/regional` workspace definitions set `required_groups = ["ai-sd-sre"]` and `abac_tag_key = uuid` `hcp-terraform/rosa-boundary/main.tf:L471-L485`, `hcp-terraform/rosa-boundary/main.tf:L1078-L1092`.

## 12. Drift

### 12.1 `docs/architecture/domain-taxonomy.md` — claims in this domain, checked against source

| Taxonomy claim | Verdict | Source cite |
|---|---|---|
| The caller makes the current request; the investigation creator is recorded on the EFS access point; the session creator is recorded on the task `docs/architecture/domain-taxonomy.md:L35` | Confirmed | `lambda/common/investigation_store.py:L188-L196`, `lambda/create-investigation/handler.py:L909-L912` |
| The close requester need not be either creator `docs/architecture/domain-taxonomy.md:L35` | Confirmed | `lambda/create-investigation/close_requests.py:L333-L346`, `tests/unit/test_close_authorization_contract.py:L395-L398` |
| "Avoid unqualified *owner*" `docs/architecture/domain-taxonomy.md:L35` | Source still uses unqualified `owner` with two meanings (section 2) | `lambda/create-investigation/handler.py:L322`, `lambda/create-investigation/handler.py:L720` |
| EFS uses `ClusterID`/`InvestigationID`, ECS uses `cluster_id`/`investigation_id` `docs/architecture/domain-taxonomy.md:L35` | Confirmed | `lambda/common/investigation_store.py:L191-L192`, `lambda/create-investigation/handler.py:L913-L914` |
| Login authenticates with an external OIDC provider; STS exchanges the token for temporary IAM role sessions; IAM compares identity and task tags for ECS Exec `docs/architecture/domain-taxonomy.md:L36` | Confirmed | `internal/aws/sts.go:L62-L67`, `deploy/regional/iam.tf:L202-L213` |
| `session join` opens a shell as the session creator `docs/architecture/domain-taxonomy.md:L29` | Confirmed (CLI `sub` check plus IAM ABAC) | `internal/cmd/join_session.go:L117-L125` |
| A named profile selects settings, not the target ROSA cluster or credentials `docs/architecture/domain-taxonomy.md:L86` | Confirmed | `internal/config/profiles.go:L17-L34` |
| `stage` and `prod` in config `docs/architecture/domain-taxonomy.md:L86` | Confirmed for Terraform (`dev`, `stage`, `prod`). Changed at ce31f08: `config init` now accepts only those three tokens or their aliases and saves the canonical one; the resolved `environment` still defaults to `prod`, and values arriving from a saved file, `ROSA_BOUNDARY_ENVIRONMENT` or a catalog are not normalized (a catalog value only has to match the profile-name pattern) | `deploy/account/variables.tf:L76-L83`, `internal/config/profiles.go:L343`, `internal/config/environment.go:L12-L32`, `internal/config/catalog.go:L153-L160` |
| Audit review uses a separately authorized audit-reader identity `docs/architecture/domain-taxonomy.md:L60` | Confirmed that audit commands use ambient AWS credentials and no Boundary sign-in; the identity itself is not defined in the repository | `internal/cmd/audit.go:L39`, `internal/cmd/audit.go:L92` |
| The stop scope "grants no additional authority" `docs/architecture/domain-taxonomy.md:L45` | Not checked here (domain 03) | — |

The taxonomy states it describes commit `bf656e1`, not the pinned commit `docs/architecture/domain-taxonomy.md:L10`.

### 12.2 Disagreements verified

| # | Doc statement | Source | Kind |
|---|---|---|---|
| D-ID-1 | "read nine deployment settings"; the disclosure table lists nine fields `docs/architecture/config-discovery.md:L3`, `docs/architecture/config-discovery.md:L16-L21` | The `config` object has ten keys; `supports_close_session` is not in the doc's inventory `lambda/create-investigation/handler.py:L1050-L1061` | DRIFT (incomplete inventory) |
| D-ID-2 | Example required group `sre-team` `docs/architecture/overview.md:L214`, `docs/architecture/overview.md:L321` | No default exists; workspace definitions set `ai-sd-sre` `hcp-terraform/rosa-boundary/main.tf:L476-L480` | DRIFT (stale example) |
| D-ID-3 | "The CLI performs two separate `AssumeRoleWithWebIdentity` calls before taking any action" `docs/architecture/overview.md:L36` | Only `session create` assumes both, and the second follows the Lambda call; other commands assume one role `internal/cmd/cli.go:L116-L146`, `internal/cmd/start_session.go:L148` | DRIFT (the same doc qualifies it at `docs/architecture/overview.md:L52`) |
| D-ID-4 | The Lambda "routes token validation by inspecting the unverified `iss` claim" `docs/architecture/overview.md:L32` | Handler source only composes `JWTVerifier.any_of(...)`; the routing mechanism is not in repository source `lambda/create-investigation/handler.py:L473-L478` | Not contradicted; mechanism **UNVERIFIED** |
| D-ID-5 | "eight hours is the Terraform fallback task timeout …, not a hard maximum" `docs/architecture/cli-authentication.md:L49-L50` | The handler rejects `task_timeout > 28800` `lambda/create-investigation/handler.py:L178-L179` | DRIFT candidate; owned by domain 02 |

### 12.3 Stale comments inside source (source-internal)

| # | Comment | Actual behaviour | Cite |
|---|---|---|---|
| S-ID-1 | "Lambda function for creating investigations (per-user IAM roles and ECS tasks)" | One shared role; no per-user roles | `deploy/regional/lambda-create-investigation.tf:L1`, `deploy/account/modules/shared-iam/oidc.tf:L9-L11` |
| S-ID-2 | Handler comment says tags are "matched against ecs:ResourceTag/username" | Key is `abac_tag_key`, default `uuid` | `lambda/create-investigation/handler.py:L277-L279`, `deploy/regional/iam.tf:L210` |
| S-ID-3 | Invoker role header: "SigV4 credentials for calling the create-investigation Lambda URL" | The CLI invokes through the SDK, not the URL | `deploy/account/modules/shared-iam/lambda-invoker.tf:L1-L4`, `internal/lambda/client.go:L224-L225` |
| S-ID-4 | Function URL CORS comment "restrict in production" with `allow_origins = ["*"]` | Unchanged for all stages | `deploy/regional/lambda-create-investigation.tf:L123-L129` |

## 13. Disposition of previous open questions

| Old ID | Old question (short) | Status now | Evidence |
|---|---|---|---|
| OQ-KC-1 | Where is the realm definition; who owns the IdP | Obsolete (subject removed) | No `deploy/keycloak/` path exists in the tree; the remaining guide states "Boundary does not deploy Keycloak" `docs/configuration/keycloak-realm-setup.md:L3-L6`. Ownership by EmployeeIDP stays `[maintainer-stated 2026-11-09]` |
| OQ-KC-2 | EmployeeIDP client configuration (mapper, `principal_tags`, `transitive_tag_keys`, flows) | Not-re-verifiable-from-source | Source only shows what it expects: `principal_tags`, `transitive_tag_keys`, tag key `roles` `internal/aws/sts.go:L144-L147`, `internal/aws/sts.go:L22` |
| OQ-KC-3 | ID-token lifespan | Not-re-verifiable-from-source | The CLI enforces only `exp > now + 30 s` `internal/auth/oidc.go:L93-L97` |
| OQ-KC-4 | Does STS still enforce the pinned thumbprint | Not-re-verifiable-from-source; detail Changed | Variable stays `sensitive` but is applied with `nonsensitive()` `deploy/account/oidc.tf:L5-L7`; the GitHub provider pins none `deploy/account/github-oidc.tf:L42-L55` |
| OQ-KC-5 | ESO/CNPG password rotation of the dev Keycloak | Obsolete | Subject removed with the Keycloak tree |
| OQ-KC-6 | Orphaned `secret-store.yaml` / `service-account.yaml` | Obsolete | Subject removed |
| OQ-KC-7 | Docs drift in `keycloak-realm-setup.md` and group names | Changed | The guide is now a short development-only page `docs/configuration/keycloak-realm-setup.md:L1-L6`; the `sre-team` example persists (D-ID-2) |
| OQ-ID-1 | Does STS set `aws:PrincipalTag/uuid` from EmployeeIDP tokens | Not-re-verifiable-from-source | Declared side unchanged: `sts:TagSession` in trust, ABAC condition `deploy/account/modules/shared-iam/oidc.tf:L31-L36`, `deploy/regional/iam.tf:L207-L212`. Maintainer answer "yes" stays `[maintainer-stated 2026-11-09]` |
| OQ-ID-2 | ID-token lifespan and re-login frequency | Not-re-verifiable-from-source | as OQ-KC-3 |
| OQ-ID-3 | `DurationSeconds` omitted | Resolved-in-source | Explicit 900 / 3600 with a 900–3600 guard `internal/cmd/root.go:L101-L104`, `internal/aws/sts.go:L51-L53`, `internal/aws/sts.go:L66`; test `internal/aws/sts_test.go:L15` |
| OQ-ID-4 | Shell survival after SRE-credential expiry; idle limit | Still-true for the source side (no refresh, no disconnect); live behaviour Not-re-verifiable-from-source | `internal/aws/session.go:L58-L64`; the doc now names an AWS 20-minute ECS Exec idle timeout, which is not in source `docs/architecture/cli-authentication.md:L51` |
| OQ-ID-5 | No Lambda test for `ABAC_TAG_KEY=uuid` | Resolved-in-source | `lambda/create-investigation/test_handler.py:L151-L165`, `lambda/create-investigation/test_handler.py:L218-L235`. Many provisioning tests still pass `abac_tag_key='username'` `lambda/create-investigation/test_handler.py:L1408` |
| OQ-ID-6 | No test tying Lambda `ABAC_TAG_KEY` to the IAM condition key | Resolved-in-source | `deploy/regional/tests/iam-ownership.tftest.hcl:L105-L114`, `deploy/regional/tests/iam-ownership.tftest.hcl:L323-L335` |
| OQ-ID-7 | Ownership gap; client-side owner check on `investigation close` conflicting with "any SRE may close" | Changed | The CLI preview "deliberately performs no authorization" `internal/cmd/close_investigation.go:L599-L600`; the service allows any authenticated group member when idle and gives the creator nothing `lambda/create-investigation/close_requests.py:L333-L346`; help text says the same `internal/cmd/cli.go:L315`. The maintainer statement now agrees with source. New per-person rules exist elsewhere: join requires `sub` = creator (A-ID-16); SRE-role access-point deletion needs seal tags (A-ID-25) |
| OQ-ID-8 | `get_config` readable without an OIDC token | Still-true, now documented as a decision | `lambda/create-investigation/handler.py:L120-L121`, `lambda/create-investigation/handler.py:L1044-L1045`, `docs/architecture/config-discovery.md:L3` |
| OQ-ID-9 | Org SCP text | Not-re-verifiable-from-source | Only references remain `internal/lambda/client.go:L224-L225`, `deploy/regional/iam.tf:L288` |
| OQ-ID-10 | Attribution: fixed role session names; CloudTrail tags | Changed in part | Session names are still fixed except `session create` step 2 `internal/cmd/cli.go:L118-L122`, `internal/cmd/start_session.go:L127-L130`. New service-side attribution: `requester_sub` in close records, `sub` in the `StopTask` reason, `ActorUsername` log event `lambda/create-investigation/close_requests.py:L627-L628`, `lambda/create-investigation/close_requests.py:L554-L555`, `lambda/create-investigation/handler.py:L379-L392`. At ce31f08 the handler's token-validation and denial log lines no longer carry username or `sub` (section 9), so Lambda-log attribution of a create request rests on the `ActorUUID`/`ActorUsername` telemetry fields and on the resource tags `lambda/create-investigation/handler.py:L343-L347`, `lambda/create-investigation/handler.py:L519-L523`. CloudTrail capture of session tags remains Not-re-verifiable-from-source |
| OQ-ID-11 | Docs drift list (`aws-iam-policies.md`, README identity table, Lambda README, `uuid-allowlist.md`, …) | Changed | `docs/configuration/aws-iam-policies.md` now covers published-content grants only `docs/configuration/aws-iam-policies.md:L1-L8`; the Lambda README describes SDK invocation and `x-oidc-token` `lambda/create-investigation/README.md:L21-L29`; `docs/configuration/` no longer contains a UUID-allowlist page. Other listed files were not re-checked item by item |
| OQ-ID-12 | Unused identity variables in the regional root | Resolved-in-source | `deploy/regional/variables.tf` no longer declares them (only `account_role_name_prefix`, issuer, client, `abac_tag_key`, `required_groups` remain in this area `deploy/regional/variables.tf:L259-L313`); the workspace file records their removal `hcp-terraform/rosa-boundary/terraform.auto.tfvars:L44-L46` |

## 14. Open questions

| ID | Question | What would settle it |
|---|---|---|
| Q-ID-1 | How does STS map `principal_tags` to session tags when `roles` carries more than one value, given the trust condition is a scalar `StringEquals` on `aws:RequestTag/roles` and the CLI models each tag as a list `internal/aws/sts.go:L144-L147`, `deploy/account/modules/shared-iam/oidc.tf:L45-L47`? | AWS documentation plus a decoded EmployeeIDP token and a CloudTrail `AssumeRoleWithWebIdentity` event |
| Q-ID-2 | Two person keys coexist: IAM compares the ABAC tag (`uuid`), while the CLI and the close service compare `sub` (`oidc_sub`). Source never states that they identify the same person one-to-one `internal/cmd/join_session.go:L117-L125`, `deploy/regional/iam.tf:L207-L212`, `lambda/create-investigation/handler.py:L722-L729`. Is one `sub` always paired with one `uuid` at the issuer? | Issuer configuration; the handler already refuses a partial match at handover, which shows the two can diverge in principle |
| Q-ID-3 | ID-token lifetime at the issuer, which decides how often T11 step 5 and T13 re-prompt | `exp − iat` of a real token |
| Q-ID-4 | Does CloudTrail record the session tags or anything person-specific for calls made as `rosa-boundary-session` / `rosa-boundary-invoker`? | A CloudTrail event from a deployed account |
| Q-ID-5 | JWKS cache lifetime, miss cooldown and issuer routing of `JWTVerifier.any_of` are properties of the Powertools layer selected by `powertools_layer_revision` `deploy/regional/lambda-create-investigation.tf:L39`, `deploy/regional/lambda-create-investigation.tf:L93`; tests imply a 300 s miss cooldown. Still open at ce31f08: a doc now names Powertools release 3.41.0 for qualification `docs/configuration/lambda-powertools.md:L21`, which is a hint, not the layer's source | The Powertools source for the pinned layer revision |
| Q-ID-6 | `request_close` rejects every `active` observation before calling `authorize_close`, so that function's `holder` and `authorized_sre` branches cannot be reached from this handler `lambda/create-investigation/close_requests.py:L572-L576`, `lambda/create-investigation/close_requests.py:L342-L345`. Are those branches exercised only by the reaper's revalidation? | Domain 03's reading of `lambda/reap-investigations/` |
| Q-ID-7 | Who can invoke the Function URL in practice: the resource policy names the invoker role, while the docs say an organization SCP blocks `lambda:InvokeFunctionUrl` for OIDC-assumed sessions `deploy/regional/lambda-create-investigation.tf:L140-L145`, `docs/architecture/overview.md:L43`? The handler keeps an `Authorization: Bearer` fallback for that path `lambda/create-investigation/handler.py:L123-L130`. Still open at ce31f08: a new mocked test shows the handler answers a Function-URL-shaped event exactly like a direct invocation `lambda/create-investigation/test_invocation_transports.py:L12-L27`, which settles handler parsing but not who is allowed to call the URL | The SCP text and a live call |
| Q-ID-8 | Does STS accept a `RoleSessionName` longer than 64 characters produced by F-ID-10? | AWS API constraint check or a test with a long `preferred_username` |
| Q-ID-9 | The definition, trust and permissions of `rosa-boundary-audit-reader` are outside the repository `deploy/account/README.md:L6` | The external role definition referenced at `docs/runbooks/audit-log-access.md:L55` |
| Q-ID-10 | `session exec` has no CLI-side `sub` comparison (A-ID-29) while `session join` has one (A-ID-16). With IAM comparing only the ABAC tag, is the difference intended, and can a caller whose ABAC tag equals the task's tag but whose `sub` differs exist (see Q-ID-2)? | Maintainer statement; issuer configuration |

## 15. Changes since d0263eb

| What changed in source | Commit / PR | Rows amended or added |
|---|---|---|
| Token cache: read through an `os.OpenRoot` directory handle, replaced by temp file + rename, explicit `chmod 0600` removed; a cache read error falls through to sign-in | `448d756` (#964) | Section 4 token-cache row; 5.1 `cached → removed`; section 7 token-cache row; section 9 token-cache row; F-ID-5; added A-ID-31, F-ID-23 |
| Profile file opened with `O_NOFOLLOW`/`O_NONBLOCK`; regular-file check on the open descriptor | `448d756` (#964) | Section 4 profile-file row; F-ID-18 |
| Browser opener validates an absolute `http`/`https` URL with a host before starting a process | `448d756` (#964) | T1 step 5; added F-ID-22 |
| `config init --environment` normalized to `prod`/`stage`/`dev` with aliases; unsupported values rejected | `d37487a` (#987) | Section 4 derived-invoker-ARN row; 5.4 first row; T4 step 1; F-ID-9; section 11 new row; 12.1 `stage`/`prod` row; added A-ID-30, F-ID-21 |
| New command `session exec` (SRE role in the pre-run, child plugin with caller streams, no CLI `sub` check) | `7d11d41` (#910) | Section 3 plugin row; T6 second row; T12 step 5; 8.6 (one row amended, one added); added A-ID-29, Q-ID-10 |
| create-investigation handler moved to the shared Powertools logger: event-key and header log lines removed; identity removed from the token-validation and denial messages; structured context keys; `close_action_accepted` emitted as a logger record with a guarded `ActorUsername`; EMF through `observability.emit` | `aeca9a0` (#929) | Section 2 Caller row; T9 new "Event parsing and transports" paragraph; section 9 five Lambda-log/EMF rows amended (headers row marked removed), one added; section 11 `POWERTOOLS_SERVICE_NAME` row; OQ-ID-10; added A-ID-32 |
| Handler line shifts from the same change (front-door checks 8, 9, 12, 13; ABAC and group checks) | `aeca9a0` (#929) | Section 4 `groups` and tags rows; T9 rows 8, 9, 12, 13; A-ID-11, A-ID-12, A-ID-28; F-ID-13 (citations only; guards unchanged) |
| New test: direct invocation and Function-URL-shaped events share one proxy contract | `aeca9a0` (#929) | T9 paragraph; Q-ID-7 (still open) |
| Powertools layer ARN moved into a local shared by the regional Python 3.14 ZIPs | `aeca9a0` (#929) | Q-ID-5 (citation; still open) |
| New `hcp-terraform/aws-creds/rosa-boundary-monitoring` root (HCP Terraform plan/apply roles for a monitoring account) | `b23dd6f` (#920) | 8.2 new row (pointer to domain 07) |
| No change since d0263eb in `deploy/account/`, `deploy/regional/{iam,iam-content,iam-content-files,account-iam,account-handoff}.tf`, `internal/aws/sts.go`, `internal/lambda/client.go`, `internal/cmd/{root,auth_options,config_sync}.go`, `docs/architecture/` | — | none (sections 8.3–8.5, T7, T8 and 12.2 re-checked, unchanged) |
